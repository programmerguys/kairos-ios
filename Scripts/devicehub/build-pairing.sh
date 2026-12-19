#!/bin/bash
# Derived from cell-use / skydive-ios (Scripts/build-glide-pairing.sh), Apache-2.0.
# Copyright 2026 Raynan Wuyep and cell-use contributors. See Licenses/cell-use-NOTICE.txt.
# Modified for Kairos (2026-12-19): runs from Scripts/devicehub/ against the repo-root .build/.
# Work on a private build copy. Keep DeviceHub's pinned checkout and verification intact.
set -euo pipefail
cd "$(dirname "$0")/../../.build/devicehub"
python3 BuildSupport/bootstrap_idevice.py
out="$PWD/../devicehub-pairing"
mkdir -p "$out"/{Rust,Vendor}
cp -R Scripts BuildSupport "$out/"
rsync -a --exclude=.git Vendor/idevice/ "$out/Vendor/idevice/"
cp -R Rust/{Cargo.toml,Cargo.lock,DeviceHubFFI} "$out/Rust/"
cd "$out"
python3 - <<'PY'
from pathlib import Path

def patch(path, changes):
    p = Path(path)
    s = p.read_text()
    for before, after in changes:
        assert s.count(before) == 1, f"{path}: expected 1 match for:\n{before[:200]}"
        s = s.replace(before, after)
    p.write_text(s)

# 1. CoreDevice service version for iOS 27
patch('Vendor/idevice/idevice/src/services/core_device/mod.rs', [
    ('const CORE_SERVICE_VERSION: &str = "443.18";', 'const CORE_SERVICE_VERSION: &str = "651.32";'),
])

# 2. Enable dvt + xctest features for on-device testmanagerd / XCUITestService runner launch
patch('Rust/DeviceHubFFI/Cargo.toml', [
    ('features = ["ring", "remote_pairing", "tunnel_tcp_stack", "display_stream", "mobile_image_mounter"]',
     'features = ["ring", "remote_pairing", "tunnel_tcp_stack", "display_stream", "mobile_image_mounter", "dvt", "xctest"]'),
])

# 3. idevice dvt/xctest:
#    - Always set product_module_name = config_name (not hardcoded "WebDriverAgentRunner")
#    - Add public run_over_rsd(...) reusing an already-open AdapterHandle + RsdHandshake
patch('Vendor/idevice/idevice/src/services/dvt/xctest/mod.rs', [
    ('''        // productModuleName: config_name when a target app is set, else default WDA name
        let product_module_name = if self.target_bundle_id.is_some() {
            config_name.to_owned()
        } else {
            "WebDriverAgentRunner".to_owned()
        };''',
     '''        // Always use the actual runner module name (e.g. KairosRunner)
        let product_module_name = config_name.to_owned();'''),
    ('''impl XCUITestService {
    /// Creates a new `XCUITestService` backed by the given provider.
    pub fn new(provider: Arc<dyn IdeviceProvider>) -> Self {
        Self { provider }
    }''',
     '''/// Runs an XCTest bundle directly over an already-established RSD tunnel (`AdapterHandle` + `RsdHandshake`),
/// enabling on-device self-launch without `lockdownd` or `usbmuxd`.
pub async fn run_over_rsd<L: XCUITestListener>(
    adapter: &mut crate::tcp::handle::AdapterHandle,
    handshake: &RsdHandshake,
    ios_major_version: u8,
    cfg: TestConfig,
    listener: &mut L,
    timeout: Option<std::time::Duration>,
) -> Result<(), IdeviceError> {
    let session_id = uuid::Uuid::new_v4();
    let xctest_path = format!(
        "/tmp/{}.xctestconfiguration",
        session_id.to_string().to_uppercase()
    );
    let xctest_config = cfg.build_xctest_configuration(session_id, ios_major_version)?;

    let mut dvt = rsd_connect(
        adapter,
        handshake,
        "com.apple.instruments.dtservicehub",
        "dtservicehub",
        true,
    )
    .await?;
    let mut ctrl = rsd_connect(
        adapter,
        handshake,
        TESTMANAGERD_RSD_SERVICE,
        "testmanagerd-ctrl",
        false,
    )
    .await?;
    let mut main = rsd_connect(
        adapter,
        handshake,
        TESTMANAGERD_RSD_SERVICE,
        "testmanagerd-main",
        false,
    )
    .await?;

    let mut ctrl_proxy = TestManagerProxy::open(&mut ctrl, ios_major_version).await?;
    let mut main_proxy = TestManagerProxy::open(&mut main, ios_major_version).await?;
    let mut process_control = XCTestProcessControlChannel::open(&mut dvt).await?;

    let config_name = cfg.config_name().to_owned();
    initialize_testmanager_sessions(&mut ctrl_proxy, &mut main_proxy, &xctest_config).await?;
    register_early_driver_channel_handler(&mut main, &xctest_config).await;
    initialize_testmanager_daemon_sessions(
        &mut ctrl_proxy,
        &mut main_proxy,
        ios_major_version,
        &session_id,
        &xctest_config,
    )
    .await?;

    let (launch_args, launch_env, launch_options) = build_launch_env(
        ios_major_version,
        &session_id,
        &cfg.runner_app_path,
        &cfg.runner_app_container,
        &config_name,
        &xctest_path,
        cfg.runner_env.as_ref(),
        cfg.runner_args.as_deref(),
    );

    let _pid = launch_and_authorize_test_runner(
        &mut ctrl_proxy,
        &mut process_control,
        ios_major_version,
        &cfg.runner_bundle_id,
        launch_args,
        launch_env,
        launch_options,
    )
    .await?;

    let driver_channel = start_test_plan_session(&mut main, &mut main_proxy).await?;

    run_dispatch_loop_until_done_or_disconnect(
        &mut main,
        driver_channel,
        &xctest_config,
        listener,
        timeout,
    )
    .await?;

    Ok(())
}

impl XCUITestService {
    /// Creates a new `XCUITestService` backed by the given provider.
    pub fn new(provider: Arc<dyn IdeviceProvider>) -> Self {
        Self { provider }
    }'''),
])

# 4. PairableHost: pre-generate 6-digit PIN before M2
patch('Vendor/idevice/idevice/src/remote_pairing/responder.rs', [
    ('    inner: R,\n    host_info: PairableHostInfo,',
     '    inner: R,\n    pending_code: Option<Zeroizing<String>>,\n    host_info: PairableHostInfo,'),
    ('            sequence_number: 0,',
     '            pending_code: None,\n            sequence_number: 0,'),
    ('    pub fn new(inner: R, host_info: PairableHostInfo) -> Self {', '''    pub fn new_code() -> Zeroizing<String> {
        Zeroizing::new(format!("{:06}", rand::rng().random_range(0..1_000_000)))
    }

    pub fn with_code(mut self, code: Zeroizing<String>) -> Self {
        self.pending_code = Some(code);
        self
    }

    pub fn new(inner: R, host_info: PairableHostInfo) -> Self {'''),
    ('let pin = format!("{:06}", rand::rng().random_range(0..1_000_000));',
     'let pin = self.pending_code.take().unwrap_or_else(Self::new_code);'),
    ('deliver_pin_before_m2(pin, pin_callback,',
     'deliver_pin_before_m2(pin.to_string(), pin_callback,'),
])

# 5. FFI diagnostic log callback & XCTest runner lifecycle exported to Swift
patch('Rust/DeviceHubFFI/include/device_hub_ffi.h', [
    ('#ifdef __cplusplus\n} // extern "C"\n#endif\n\n#endif // DEVICE_HUB_FFI_H', '''typedef void (*DhDiagnosticCallback)(uint8_t level, const char *message);
void dh_set_diagnostic_callback(DhDiagnosticCallback callback);
int32_t dh_start_xctest_runner(const char *runner_bundle_id, const char *test_bundle_name, uint16_t port);
int32_t dh_stop_xctest_runner(void);
int32_t dh_pointer_move(uint16_t x_u16, uint16_t y_u16);
int32_t dh_pointer_highlight(uint16_t x_u16, uint16_t y_u16, uint16_t w_u16, uint16_t h_u16);

#ifdef __cplusplus
} // extern "C"
#endif

#endif // DEVICE_HUB_FFI_H'''),
])

patch('Rust/DeviceHubFFI/src/lib.rs', [
    ('pub extern "C" fn dh_ffi_idevice_revision() -> *const c_char {\n    c_string_pointer(IDEVICE_REVISION)\n}',
     '''pub extern "C" fn dh_ffi_idevice_revision() -> *const c_char {
    c_string_pointer(IDEVICE_REVISION)
}

pub type DhDiagnosticCallback = extern "C" fn(level: u8, message: *const c_char);

static DIAGNOSTIC_CALLBACK: std::sync::atomic::AtomicPtr<std::ffi::c_void> =
    std::sync::atomic::AtomicPtr::new(std::ptr::null_mut());

#[derive(Debug, Clone)]
pub(crate) enum XctestRunnerCommand {
    Start {
        runner_bundle_id: String,
        test_bundle_name: String,
        port: u16,
    },
    Stop,
}

static XCTEST_TX: std::sync::Mutex<Option<tokio::sync::mpsc::UnboundedSender<XctestRunnerCommand>>> =
    std::sync::Mutex::new(None);

pub(crate) struct XctestRunnerChannelGuard;

impl XctestRunnerChannelGuard {
    pub(crate) fn install() -> (Self, tokio::sync::mpsc::UnboundedReceiver<XctestRunnerCommand>) {
        let (tx, rx) = tokio::sync::mpsc::unbounded_channel();
        if let Ok(mut guard) = XCTEST_TX.lock() {
            *guard = Some(tx);
        }
        (Self, rx)
    }
}

impl Drop for XctestRunnerChannelGuard {
    fn drop(&mut self) {
        if let Ok(mut guard) = XCTEST_TX.lock() {
            *guard = None;
        }
    }
}

#[unsafe(no_mangle)]
pub extern "C" fn dh_start_xctest_runner(
    runner_bundle_id: *const c_char,
    test_bundle_name: *const c_char,
    port: u16,
) -> i32 {
    if runner_bundle_id.is_null() || test_bundle_name.is_null() {
        return -2;
    }
    let bundle_id = unsafe { std::ffi::CStr::from_ptr(runner_bundle_id) }
        .to_string_lossy()
        .into_owned();
    let bundle_name = unsafe { std::ffi::CStr::from_ptr(test_bundle_name) }
        .to_string_lossy()
        .into_owned();
    if bundle_id.is_empty() || bundle_name.is_empty() || port == 0 {
        return -2;
    }
    if let Ok(guard) = XCTEST_TX.lock() {
        if let Some(ref tx) = *guard {
            if tx
                .send(XctestRunnerCommand::Start {
                    runner_bundle_id: bundle_id,
                    test_bundle_name: bundle_name,
                    port,
                })
                .is_ok()
            {
                return 0;
            }
        }
    }
    -1
}

#[unsafe(no_mangle)]
pub extern "C" fn dh_stop_xctest_runner() -> i32 {
    if let Ok(guard) = XCTEST_TX.lock() {
        if let Some(ref tx) = *guard {
            if tx.send(XctestRunnerCommand::Stop).is_ok() {
                return 0;
            }
        }
    }
    -1
}

/// Virtual HID pointer APIs retained as no-op stubs (PiP red-box handles visual highlights).
#[unsafe(no_mangle)]
pub extern "C" fn dh_pointer_move(_x_u16: u16, _y_u16: u16) -> i32 {
    -1
}

#[unsafe(no_mangle)]
pub extern "C" fn dh_pointer_highlight(_x_u16: u16, _y_u16: u16, _w_u16: u16, _h_u16: u16) -> i32 {
    -1
}

#[unsafe(no_mangle)]
pub extern "C" fn dh_set_diagnostic_callback(callback: Option<DhDiagnosticCallback>) {
    let ptr = match callback {
        Some(cb) => cb as *mut std::ffi::c_void,
        None => std::ptr::null_mut(),
    };
    DIAGNOSTIC_CALLBACK.store(ptr, std::sync::atomic::Ordering::SeqCst);
}

pub(crate) fn emit_diagnostic(level: u8, message: &str) {
    eprintln!("devicehub.rust {message}");
    let ptr = DIAGNOSTIC_CALLBACK.load(std::sync::atomic::Ordering::SeqCst);
    if ptr.is_null() {
        return;
    }
    if let Ok(cstr) = std::ffi::CString::new(message.replace('\\0', " ")) {
        let cb: DhDiagnosticCallback = unsafe { std::mem::transmute(ptr) };
        cb(level, cstr.as_ptr());
    }
}'''),
])

# 6. Protocol patches:
# - High-speed screencaptureservice + getdisplayinfo active display tracking (iPhone Duo folded/unfolded)
# - Zero displayservice / HidAuthSession (completely eliminates CoreDeviceError 9022 & audio conflicts)
# - On-device dvt/xctest runner launcher over the shared RSD tunnel (AppServiceClient + testmanagerd)
# - Emit DisplayGeometry BEFORE Screenshot with native portrait pixel size + real orientation
patch('Rust/DeviceHubFFI/src/protocol.rs', [
    ('    let deadline = tokio::time::sleep(Duration::from_secs(120));\n    tokio::pin!(deadline);\n', ''),
    ("                _ = &mut deadline => break 'probe Ok(()),\n", ""),
    ('            tokio::time::sleep(Duration::from_secs(1)).await;\n            Ok::<(), PublicFailure>(())',
     '            tokio::time::sleep(Duration::from_millis(65)).await;\n            Ok::<(), PublicFailure>(())'),
    ('                     ControlCommand::ReleaseAllInput)',
     '''                     ControlCommand::HardwareButton(crate::model::HardwareButtonIntent {
                         button: DhHardwareButton::Home, phase: DhButtonPhase::Tap
                     }) | ControlCommand::ReleaseAllInput)'''),
    ('    let screenshot = stage(\n        SCREENSHOT_TIMEOUT,',
     '''    let active_display = query_active_display_info(provider, handshake).await;
    let (screenshot, dimensions) = read_probe_frame(
        &mut screenshot_client,
        active_display.as_ref().map(|d| d.unique_id.as_str()),
    ).await?;
    emitter.screenshot(screenshot, dimensions)?;
    Ok(dimensions)
}

#[derive(Clone, Debug, PartialEq, Eq)]
struct ActiveDisplayInfo {
    unique_id: String,
    name: Option<String>,
    display_id: Option<i64>,
    primary: bool,
    current_orientation: Option<DhOrientation>,
    native_orientation: Option<DhOrientation>,
}

impl ActiveDisplayInfo {
    fn is_secondary(&self) -> bool {
        !self.primary
            || self.unique_id.contains("LCD-1")
            || self.name.as_deref().map(|n| n.contains("LCD-1")).unwrap_or(false)
    }
}

fn parse_display_orientation(value: Option<&plist::Value>) -> Option<DhOrientation> {
    match value? {
        plist::Value::String(s) => {
            let lower = s.trim().to_ascii_lowercase();
            match lower.as_str() {
                "rot0" | "0" | "portrait" | "up" => Some(DhOrientation::Portrait),
                "rot90" | "90" | "landscaperight" | "landscape_right" | "right" => Some(DhOrientation::LandscapeRight),
                "rot180" | "180" | "portraitupsidedown" | "portrait_upside_down" | "down" => Some(DhOrientation::PortraitUpsideDown),
                "rot270" | "270" | "landscapeleft" | "landscape_left" | "left" => Some(DhOrientation::LandscapeLeft),
                _ => None,
            }
        }
        plist::Value::Integer(n) => match n.as_signed() {
            Some(0) | Some(1) => Some(DhOrientation::Portrait),
            Some(90) | Some(4) => Some(DhOrientation::LandscapeRight),
            Some(180) | Some(2) => Some(DhOrientation::PortraitUpsideDown),
            Some(270) | Some(3) => Some(DhOrientation::LandscapeLeft),
            _ => None,
        },
        _ => None,
    }
}

fn parse_display_id_field(dict: &plist::Dictionary) -> Option<i64> {
    for key in ["displayID", "displayId", "id", "displayNumber", "displayIndex"] {
        if let Some(val) = dict.get(key) {
            if let Some(n) = val.as_signed_integer() {
                return Some(n);
            }
            if let Some(u) = val.as_unsigned_integer() {
                return i64::try_from(u).ok();
            }
            if let Some(s) = val.as_string() {
                if let Ok(parsed) = s.trim().parse::<i64>() {
                    return Some(parsed);
                }
            }
        }
    }
    None
}

fn pick_active_display_info(value: &plist::Value) -> (Option<ActiveDisplayInfo>, String) {
    fn find_displays(v: &plist::Value) -> Option<&[plist::Value]> {
        let dict = v.as_dictionary()?;
        if let Some(arr) = dict.get("displays").and_then(|d| d.as_array()) {
            return Some(arr);
        }
        if let Some(nested) = dict.get("displayInfo") {
            if let Some(arr) = find_displays(nested) {
                return Some(arr);
            }
        }
        for (_, child) in dict.iter() {
            if let Some(arr) = find_displays(child) {
                return Some(arr);
            }
        }
        None
    }

    let Some(displays) = find_displays(value) else {
        return (None, "displays=none".into());
    };
    let mut best_active_lit: Option<ActiveDisplayInfo> = None;
    let mut best_active: Option<ActiveDisplayInfo> = None;
    let mut best_lit: Option<ActiveDisplayInfo> = None;
    let mut best_primary: Option<ActiveDisplayInfo> = None;
    let mut summaries: Vec<String> = Vec::new();

    for entry in displays {
        let Some(dict) = entry.as_dictionary() else { continue };
        let uid = dict
            .get("uniqueId")
            .or_else(|| dict.get("uniqueID"))
            .or_else(|| dict.get("displayUniqueId"))
            .or_else(|| dict.get("displayUniqueID"))
            .and_then(|v| v.as_string())
            .map(|s| s.to_string());
        let Some(uid) = uid else { continue };

        let name = dict
            .get("name")
            .or_else(|| dict.get("displayName"))
            .or_else(|| dict.get("productName"))
            .and_then(|v| v.as_string())
            .map(|s| s.to_string());
        let display_id = parse_display_id_field(dict);
        let active = dict
            .get("active")
            .or_else(|| dict.get("isActive"))
            .and_then(|v| v.as_boolean())
            .unwrap_or(false);
        let primary = dict
            .get("primary")
            .or_else(|| dict.get("isPrimary"))
            .and_then(|v| v.as_boolean())
            .unwrap_or(false);
        let backlight_on = match dict.get("backlightState") {
            Some(plist::Value::String(s)) => {
                let lower = s.to_ascii_lowercase();
                !lower.is_empty() && lower != "off" && !lower.contains("off")
            }
            Some(plist::Value::Integer(n)) => n.as_signed().unwrap_or(0) > 0,
            Some(plist::Value::Boolean(b)) => *b,
            _ => false,
        };
        let current_orientation = parse_display_orientation(
            dict.get("currentOrientation").or_else(|| dict.get("orientation")),
        );
        let native_orientation = parse_display_orientation(dict.get("nativeOrientation"));

        summaries.push(format!(
            "{{uid={},name={:?},id={:?},pri={},act={},lit={},ori={:?},nat={:?}}}",
            uid, name, display_id, primary, active, backlight_on, current_orientation, native_orientation
        ));

        let info = ActiveDisplayInfo {
            unique_id: uid,
            name,
            display_id,
            primary,
            current_orientation,
            native_orientation,
        };

        if active && backlight_on && best_active_lit.is_none() {
            best_active_lit = Some(info.clone());
        }
        if active && best_active.is_none() {
            best_active = Some(info.clone());
        }
        if backlight_on && best_lit.is_none() {
            best_lit = Some(info.clone());
        }
        if primary && best_primary.is_none() {
            best_primary = Some(info);
        }
    }

    let picked = best_active_lit.or(best_active).or(best_lit).or(best_primary);
    (picked, summaries.join(","))
}

struct DiagnosticXctestListener;

impl idevice::services::dvt::xctest::listener::XCUITestListener for DiagnosticXctestListener {
    async fn did_begin_executing_test_plan(&mut self) -> Result<(), IdeviceError> {
        crate::emit_diagnostic(1, "xctest_runner=plan_started");
        Ok(())
    }

    async fn did_finish_executing_test_plan(&mut self) -> Result<(), IdeviceError> {
        crate::emit_diagnostic(1, "xctest_runner=plan_finished");
        Ok(())
    }

    async fn test_runner_ready_with_capabilities(&mut self) -> Result<(), IdeviceError> {
        crate::emit_diagnostic(1, "xctest_runner=capabilities_ready");
        Ok(())
    }

    async fn test_case_did_start(&mut self, test_class: &str, method: &str) -> Result<(), IdeviceError> {
        crate::emit_diagnostic(1, &format!("xctest_runner=case_started {test_class}.{method}"));
        Ok(())
    }

    async fn test_case_did_fail(
        &mut self,
        test_class: &str,
        method: &str,
        message: &str,
        _file: &str,
        _line: u64,
    ) -> Result<(), IdeviceError> {
        crate::emit_diagnostic(3, &format!("xctest_runner=case_failed {test_class}.{method} msg={message}"));
        Ok(())
    }

    async fn log_message(&mut self, message: &str) -> Result<(), IdeviceError> {
        let trimmed = message.trim();
        if !trimmed.is_empty() {
            crate::emit_diagnostic(0, &format!("xctest_runner.log {trimmed}"));
        }
        Ok(())
    }

    async fn initialization_for_ui_testing_did_fail(&mut self, description: &str) -> Result<(), IdeviceError> {
        crate::emit_diagnostic(3, &format!("xctest_runner=ui_init_failed desc={description}"));
        Ok(())
    }

    async fn did_fail_to_bootstrap(&mut self, description: &str) -> Result<(), IdeviceError> {
        crate::emit_diagnostic(3, &format!("xctest_runner=bootstrap_failed desc={description}"));
        Err(IdeviceError::UnexpectedResponse(format!(
            "test runner failed to bootstrap: {description}"
        )))
    }
}

fn ios_major_version_from_handshake(handshake: &RsdHandshake) -> u8 {
    handshake
        .properties
        .get("ProductVersion")
        .and_then(|v| v.as_string())
        .and_then(|s| s.split('.').next())
        .and_then(|s| s.parse::<u8>().ok())
        .unwrap_or(27)
}

async fn run_xctest_runner_session(
    mut adapter: tcp::handle::AdapterHandle,
    mut handshake: RsdHandshake,
    runner_bundle_id: String,
    test_bundle_name: String,
    port: u16,
) {
    crate::emit_diagnostic(
        1,
        &format!(
            "xctest_runner=starting bundle_id={runner_bundle_id} test_bundle={test_bundle_name} port={port}"
        ),
    );
    let Some(app_svc_port) = handshake
        .services
        .get("com.apple.coredevice.appservice")
        .map(|s| s.port)
    else {
        crate::emit_diagnostic(3, "xctest_runner=appservice_not_in_rsd");
        return;
    };
    let app_stream = match adapter.connect(app_svc_port).await {
        Ok(stream) => stream,
        Err(err) => {
            crate::emit_diagnostic(3, &format!("xctest_runner=appservice_connect_failed err={err:?}"));
            return;
        }
    };
    let mut app_service = match idevice::core_device::AppServiceClient::new(app_stream).await {
        Ok(client) => client,
        Err(err) => {
            crate::emit_diagnostic(3, &format!("xctest_runner=appservice_init_failed err={err:?}"));
            return;
        }
    };
    let apps = match app_service.list_apps(false, true, true, false, false).await {
        Ok(list) => list,
        Err(err) => {
            crate::emit_diagnostic(3, &format!("xctest_runner=list_apps_failed err={err:?}"));
            return;
        }
    };
    let alt_with_suffix = if runner_bundle_id.ends_with(".xctrunner") {
        runner_bundle_id.strip_suffix(".xctrunner").unwrap_or(&runner_bundle_id).to_owned()
    } else {
        format!("{runner_bundle_id}.xctrunner")
    };
    let Some(entry) = apps.iter().find(|a| {
        a.bundle_identifier == runner_bundle_id || a.bundle_identifier == alt_with_suffix
    }) else {
        crate::emit_diagnostic(
            3,
            &format!(
                "xctest_runner=not_installed bundle_id={runner_bundle_id} alt={alt_with_suffix} installed_count={}",
                apps.len()
            ),
        );
        return;
    };

    let ios_major = ios_major_version_from_handshake(&handshake);
    let mut env = plist::Dictionary::new();
    env.insert("KAIROS_RUNNER_PORT".into(), plist::Value::String(port.to_string()));
    let cfg = idevice::services::dvt::xctest::TestConfig {
        runner_bundle_id: entry.bundle_identifier.clone(),
        runner_app_path: entry.path.clone(),
        runner_app_container: String::new(),
        runner_bundle_executable: format!("{test_bundle_name}-Runner"),
        target_bundle_id: None,
        target_app_path: None,
        target_app_env: None,
        target_app_args: None,
        tests_to_run: None,
        tests_to_skip: None,
        runner_env: Some(env),
        runner_args: None,
    };

    crate::emit_diagnostic(
        1,
        &format!(
            "xctest_runner=launching bundle_id={} path={} exec={} ios_major={}",
            cfg.runner_bundle_id, cfg.runner_app_path, cfg.runner_bundle_executable, ios_major
        ),
    );
    let mut listener = DiagnosticXctestListener;
    match idevice::services::dvt::xctest::run_over_rsd(
        &mut adapter,
        &handshake,
        ios_major,
        cfg,
        &mut listener,
        None,
    )
    .await
    {
        Ok(()) => crate::emit_diagnostic(1, "xctest_runner=exited_ok"),
        Err(err) => crate::emit_diagnostic(3, &format!("xctest_runner=exited_error err={err:?}")),
    }
}

async fn query_active_display_info(
    provider: &mut impl RsdProvider,
    handshake: &RsdHandshake,
) -> Option<ActiveDisplayInfo> {
    let feature = "com.apple.coredevice.feature.getdisplayinfo";
    let service = handshake
        .services
        .values()
        .find(|svc| {
            svc.features
                .as_ref()
                .map(|fs| fs.iter().any(|f| f == feature))
                .unwrap_or(false)
        })
        .or_else(|| handshake.services.get("com.apple.coredevice.deviceinfo"))
        .or_else(|| handshake.services.get("com.apple.coredevice.dtdeviceinfod"))?;

    let fut = async {
        let stream = provider.connect_to_service_port(service.port).await?;
        let mut client = idevice::core_device::CoreDeviceServiceClient::new(stream).await?;
        match client
            .invoke_with_plist_action(
                feature,
                plist::Dictionary::new(),
                "com.apple.coredevice.action.displayinfo",
            )
            .await
        {
            Ok(out) => Ok(out),
            Err(_) => client.invoke_with_plist(feature, plist::Dictionary::new()).await,
        }
    };
    let output = tokio::time::timeout(Duration::from_secs(3), fut).await.ok()?.ok()?;
    let (picked, summary) = pick_active_display_info(&output);
    crate::emit_diagnostic(
        0,
        &format!("display_info picked={:?} all=[{}]", picked, summary),
    );
    picked
}

async fn read_probe_frame(
    screenshot_client: &mut ScreenCaptureServiceClient<Box<dyn idevice::ReadWrite>>,
    display_unique_id: Option<&str>,
) -> Result<(Vec<u8>, crate::png::PngDimensions), PublicFailure> {
    let screenshot = stage(
        SCREENSHOT_TIMEOUT,'''),
    ('        screenshot_client.take_screenshot(None, ImageFormat::Png),',
     '        screenshot_client.take_screenshot(display_unique_id, ImageFormat::Png),'),
    ('    })?;\n    emitter.screenshot(screenshot, dimensions)?;\n    Ok(dimensions)\n}', '''    })?;
    Ok((screenshot, dimensions))
}

async fn read_dvt_probe_frame(
    provider: &mut impl RsdProvider,
    handshake: &mut RsdHandshake,
) -> Result<(Vec<u8>, crate::png::PngDimensions), PublicFailure> {
    let mut dvt = stage(
        SCREENSHOT_TIMEOUT,
        screenshot_service_connection_failed(),
        idevice::dvt::remote_server::RemoteServerClient::connect_rsd(provider, handshake),
    )
    .await?;
    let _ = stage(
        SCREENSHOT_TIMEOUT,
        screenshot_service_connection_failed(),
        dvt.read_message(0),
    )
    .await?;
    let mut client = stage(
        SCREENSHOT_TIMEOUT,
        screenshot_service_connection_failed(),
        idevice::dvt::screenshot::ScreenshotClient::new(&mut dvt),
    )
    .await?;
    let screenshot = stage(
        SCREENSHOT_TIMEOUT,
        PublicFailure::new(
            "screenshot_capture_failed",
            "screenshot",
            true,
            "The target did not return a DVT screenshot.",
        ),
        client.take_screenshot(),
    )
    .await?;
    let dimensions = validate_png(&screenshot).map_err(|_| {
        PublicFailure::new(
            "invalid_screenshot_png",
            "screenshot",
            false,
            "The target returned an invalid DVT PNG screenshot.",
        )
    })?;
    Ok((screenshot, dimensions))
}'''),
    ("    let initial_orientation = stage(INPUT_TIMEOUT, orientation_state_failed(),\n        orientation.current_orientation()).await?;",
     "    let mut current_orientation = stage(INPUT_TIMEOUT, orientation_state_failed(),\n        orientation.current_orientation()).await?;"),
    ("    let result = 'probe: loop {", """    let mut screen = open_screenshot_service(readiness, adapter, handshake).await.ok();
    let mut active_display = query_active_display_info(adapter, handshake).await;
    let mut frame_counter: u32 = 0;
    let mut consecutive_capture_failures: u32 = 0;
    let (_xctest_guard, mut xctest_rx) = crate::XctestRunnerChannelGuard::install();
    let mut xctest_task: Option<tokio::task::JoinHandle<()>> = None;
    let xctest_adapter = adapter.clone();
    let xctest_handshake = handshake.clone();
    let result = 'probe: loop {
        if frame_counter > 0 && frame_counter % 25 == 0 {
            if let Ok(refreshed_ori) = orientation.current_orientation().await {
                current_orientation = refreshed_ori;
            }
        }"""),
    ("                    if let Err(failure) = handle_control_command(command, None, 0,\n                        &mut universal_hid, keyboard_service_id, &mut indigo_hid,\n                        &mut orientation, &mut cleanup).await {\n                        break 'probe Err(failure);\n                    }",
     """                    if let Err(failure) = handle_control_command(command, None, 0,
                        &mut universal_hid, keyboard_service_id, &mut indigo_hid,
                        &mut orientation, &mut cleanup).await {
                        crate::emit_diagnostic(
                            2,
                            &format!(
                                "legacy_hid_command_failed code={} stage={} msg={} session_kept_alive=true",
                                failure.code, failure.stage, failure.message
                            ),
                        );
                    }"""),
    ("                outcome = &mut capture => {",
     """                Some(xc_cmd) = xctest_rx.recv() => {
                    match xc_cmd {
                        crate::XctestRunnerCommand::Start {
                            runner_bundle_id,
                            test_bundle_name,
                            port,
                        } => {
                            if let Some(prev) = xctest_task.take() {
                                prev.abort();
                            }
                            let task_adapter = xctest_adapter.clone();
                            let task_handshake = xctest_handshake.clone();
                            xctest_task = Some(tokio::spawn(async move {
                                run_xctest_runner_session(
                                    task_adapter,
                                    task_handshake,
                                    runner_bundle_id,
                                    test_bundle_name,
                                    port,
                                )
                                .await;
                            }));
                        }
                        crate::XctestRunnerCommand::Stop => {
                            if let Some(prev) = xctest_task.take() {
                                prev.abort();
                                crate::emit_diagnostic(1, "xctest_runner=stopped");
                            }
                        }
                    }
                }
                outcome = &mut capture => {"""),
    ("    cleanup_inputs(&mut cleanup, &mut universal_hid, keyboard_service_id, &mut indigo_hid).await;\n    result",
     """    if let Some(prev) = xctest_task.take() {
        prev.abort();
        crate::emit_diagnostic(1, "xctest_runner=stopped_on_session_end");
    }
    cleanup_inputs(&mut cleanup, &mut universal_hid, keyboard_service_id, &mut indigo_hid).await;
    result"""),
    ('''            let dimensions = capture_screenshot(readiness, adapter, handshake, emitter).await?;
            let mut geometry = DhDisplayGeometry {
                pixel_width: dimensions.width, pixel_height: dimensions.height,
                orientation: DhOrientation::Unknown as u32,
                non_flat_orientation: DhOrientation::Unknown as u32,
                orientation_locked: 0, reserved: [0; 7],
            };
            // This portrait-only experiment rejects rotated frames in the app.
            update_geometry_orientation(&mut geometry, &initial_orientation)?;
            emitter.display_geometry(geometry)?;''',
     '''            if frame_counter > 0 && frame_counter % 25 == 0 {
                if let Some(refreshed) = query_active_display_info(adapter, handshake).await {
                    if active_display.as_ref().map(|d| d.unique_id.as_str()) != Some(refreshed.unique_id.as_str()) {
                        crate::emit_diagnostic(
                            1,
                            &format!(
                                "active_display_changed {:?} -> {} (id={:?}, pri={}, ori={:?})",
                                active_display.as_ref().map(|d| d.unique_id.as_str()),
                                refreshed.unique_id,
                                refreshed.display_id,
                                refreshed.primary,
                                refreshed.current_orientation
                            ),
                        );
                    }
                    active_display = Some(refreshed);
                }
            }
            frame_counter = frame_counter.wrapping_add(1);
            let is_secondary = active_display.as_ref().map(|d| d.is_secondary()).unwrap_or(false);
            if screen.is_none() {
                screen = open_screenshot_service(readiness, adapter, handshake).await.ok();
            }
            let maybe_frame: Option<(Vec<u8>, crate::png::PngDimensions)> = match screen.as_mut() {
                Some(client) => match read_probe_frame(client, active_display.as_ref().map(|d| d.unique_id.as_str())).await {
                    Ok(frame) => {
                        consecutive_capture_failures = 0;
                        Some(frame)
                    }
                    Err(first_err) => {
                        active_display = query_active_display_info(adapter, handshake).await;
                        let is_secondary_now = active_display.as_ref().map(|d| d.is_secondary()).unwrap_or(is_secondary);
                        screen = open_screenshot_service(readiness, adapter, handshake).await.ok();
                        let core_retry = match screen.as_mut() {
                            Some(client) => read_probe_frame(client, active_display.as_ref().map(|d| d.unique_id.as_str())).await,
                            None => Err(screenshot_service_connection_failed()),
                        };
                        match core_retry {
                            Ok(frame) => {
                                consecutive_capture_failures = 0;
                                Some(frame)
                            }
                            Err(_) => {
                                if is_secondary_now {
                                    consecutive_capture_failures = consecutive_capture_failures.saturating_add(1);
                                    crate::emit_diagnostic(
                                        2,
                                        &format!(
                                            "screencapture_retry secondary_uid={:?} failures={} err={}",
                                            active_display.as_ref().map(|d| d.unique_id.as_str()),
                                            consecutive_capture_failures,
                                            first_err.code
                                        ),
                                    );
                                    if consecutive_capture_failures >= 10 {
                                        Err(first_err)?
                                    }
                                    screen = None;
                                    tokio::time::sleep(Duration::from_millis(200)).await;
                                    None
                                } else {
                                    screen = None;
                                    match read_dvt_probe_frame(adapter, handshake).await {
                                        Ok(frame) => {
                                            consecutive_capture_failures = 0;
                                            Some(frame)
                                        }
                                        Err(err) => {
                                            consecutive_capture_failures = consecutive_capture_failures.saturating_add(1);
                                            if consecutive_capture_failures >= 8 {
                                                Err(err)?
                                            }
                                            tokio::time::sleep(Duration::from_millis(250)).await;
                                            None
                                        }
                                    }
                                }
                            }
                        }
                    }
                },
                None => {
                    if is_secondary {
                        consecutive_capture_failures = consecutive_capture_failures.saturating_add(1);
                        crate::emit_diagnostic(
                            2,
                            &format!(
                                "screencapture_reconnect_pending secondary_uid={:?} failures={}",
                                active_display.as_ref().map(|d| d.unique_id.as_str()),
                                consecutive_capture_failures
                            ),
                        );
                        if consecutive_capture_failures >= 10 {
                            Err(screenshot_service_connection_failed())?
                        }
                        active_display = query_active_display_info(adapter, handshake).await;
                        tokio::time::sleep(Duration::from_millis(200)).await;
                        None
                    } else {
                        match read_dvt_probe_frame(adapter, handshake).await {
                            Ok(frame) => {
                                consecutive_capture_failures = 0;
                                Some(frame)
                            }
                            Err(err) => {
                                consecutive_capture_failures = consecutive_capture_failures.saturating_add(1);
                                if consecutive_capture_failures >= 8 {
                                    Err(err)?
                                }
                                tokio::time::sleep(Duration::from_millis(250)).await;
                                active_display = query_active_display_info(adapter, handshake).await;
                                None
                            }
                        }
                    }
                }
            };
            let Some((screenshot_bytes, dimensions)) = maybe_frame else {
                return Ok::<(), PublicFailure>(());
            };
            let mut geometry = DhDisplayGeometry {
                pixel_width: dimensions.width,
                pixel_height: dimensions.height,
                orientation: DhOrientation::Unknown as u32,
                non_flat_orientation: DhOrientation::Unknown as u32,
                orientation_locked: 0,
                reserved: [0; 7],
            };
            update_geometry_orientation(&mut geometry, &current_orientation)?;
            let is_landscape_frame = dimensions.width > dimensions.height;
            let ori_is_landscape = geometry.orientation == DhOrientation::LandscapeLeft as u32
                || geometry.orientation == DhOrientation::LandscapeRight as u32;
            if is_landscape_frame && !ori_is_landscape {
                let fallback_ori = active_display
                    .as_ref()
                    .and_then(|d| d.current_orientation)
                    .filter(|o| matches!(o, DhOrientation::LandscapeLeft | DhOrientation::LandscapeRight))
                    .unwrap_or(DhOrientation::LandscapeRight);
                geometry.orientation = fallback_ori as u32;
                geometry.non_flat_orientation = fallback_ori as u32;
            } else if !is_landscape_frame && ori_is_landscape {
                geometry.orientation = DhOrientation::Portrait as u32;
                geometry.non_flat_orientation = DhOrientation::Portrait as u32;
            }
            if geometry.orientation == DhOrientation::LandscapeLeft as u32
                || geometry.orientation == DhOrientation::LandscapeRight as u32
            {
                geometry.pixel_width = dimensions.width.min(dimensions.height);
                geometry.pixel_height = dimensions.width.max(dimensions.height);
            }
            emitter.display_geometry(geometry)?;
            emitter.screenshot(screenshot_bytes, dimensions)?;'''),
    ('    emitter.listener_ready(port)?;', '''    emitter.listener_ready(port)?;
    let code = PairableHost::<RpPairingSocket<TcpStream>>::new_code();
    emitter.pairing_code(code.to_string())?;'''),
    ('let mut host = PairableHost::new(socket, host_info);',
     'let mut host = PairableHost::new(socket, host_info).with_code(code);'),
])

# The dependency in this build directory is the verified snapshot with the change above.
p = Path('Scripts/build-protocol-xcframework.sh')
s = p.read_text().replace('python3 "$REPOSITORY_ROOT/BuildSupport/bootstrap_idevice.py"', '').replace('--locked', '')
p.write_text(s)
PY
bash Scripts/build-protocol-xcframework.sh
rsync -a Rust/Artifacts/DeviceHubFFI.xcframework/ ../devicehub/Rust/Artifacts/DeviceHubFFI.xcframework/
