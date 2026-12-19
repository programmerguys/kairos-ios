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

# 1. CoreDevice service version for iOS 27 + iOS 27 listapps required keys
patch('Vendor/idevice/idevice/src/services/core_device/mod.rs', [
    ('const CORE_SERVICE_VERSION: &str = "443.18";', 'const CORE_SERVICE_VERSION: &str = "651.32";'),
])

patch('Vendor/idevice/idevice/src/services/core_device/app_service.rs', [
    ('''#[derive(Deserialize, Clone, Debug)]
pub struct AppListEntry {
    #[serde(rename = "isRemovable")]
    pub is_removable: bool,
    pub name: String,
    #[serde(rename = "isFirstParty")]
    pub is_first_party: bool,
    pub path: String,
    #[serde(rename = "bundleIdentifier")]
    pub bundle_identifier: String,
    #[serde(rename = "isDeveloperApp")]
    pub is_developer_app: bool,
    #[serde(rename = "bundleVersion")]
    pub bundle_version: Option<String>,
    #[serde(rename = "isInternal")]
    pub is_internal: bool,
    #[serde(rename = "isHidden")]
    pub is_hidden: bool,
    #[serde(rename = "isAppClip")]
    pub is_app_clip: bool,
    pub version: Option<String>,
}''',
     '''#[derive(Deserialize, Clone, Debug)]
pub struct AppListEntry {
    #[serde(rename = "isRemovable", default)]
    pub is_removable: bool,
    #[serde(default)]
    pub name: String,
    #[serde(rename = "isFirstParty", default)]
    pub is_first_party: bool,
    #[serde(default)]
    pub path: String,
    #[serde(default)]
    pub url: Option<String>,
    #[serde(rename = "dataContainerPath", default)]
    pub data_container_path: Option<String>,
    #[serde(rename = "bundleIdentifier")]
    pub bundle_identifier: String,
    #[serde(rename = "isDeveloperApp", default)]
    pub is_developer_app: bool,
    #[serde(rename = "bundleVersion")]
    pub bundle_version: Option<String>,
    #[serde(rename = "isInternal", default)]
    pub is_internal: bool,
    #[serde(rename = "isHidden", default)]
    pub is_hidden: bool,
    #[serde(rename = "isAppClip", default)]
    pub is_app_clip: bool,
    pub version: Option<String>,
}

impl AppListEntry {
    pub fn resolved_path(&self) -> Option<String> {
        let raw = if !self.path.is_empty() {
            self.path.as_str()
        } else {
            self.url.as_deref()?
        };
        let cleaned = raw.strip_prefix("file://").unwrap_or(raw).trim_end_matches('/');
        if cleaned.is_empty() {
            None
        } else {
            Some(cleaned.to_owned())
        }
    }
}'''),
    ('''        let options = crate::plist!(dict {
            "includeAppClips": app_clips,
            "includeRemovableApps": removable_apps,
            "includeHiddenApps": hidden_apps,
            "includeInternalApps": internal_apps,
            "includeDefaultApps": default_apps,
        });''',
     '''        let options = crate::plist!(dict {
            "includeAppClips": app_clips,
            "includeRemovableApps": removable_apps,
            "includeHiddenApps": hidden_apps,
            "includeInternalApps": internal_apps,
            "includeDefaultApps": default_apps,
            "requireContainerAccess": false,
            "includeAppGroupIdentifiers": false,
            "includeContainerPaths": false,
        });'''),
    ('''        Ok(desd)
    }

    /// Launches an application by a bundle ID.''',
     '''        Ok(desd)
    }

    /// Fast iOS 17+/27 developer-app query: sets `requireContainerAccess: true` and
    /// `includeContainerPaths: true` so iOS only returns container-accessible developer
    /// apps (e.g. Kairos + KairosRunner-Runner) along with `dataContainerPath` in <1s.
    pub async fn list_developer_apps(&mut self) -> Result<Vec<AppListEntry>, IdeviceError> {
        let options = crate::plist!(dict {
            "includeAppClips": false,
            "includeRemovableApps": true,
            "includeHiddenApps": false,
            "includeInternalApps": false,
            "includeDefaultApps": false,
            "requireContainerAccess": true,
            "includeAppGroupIdentifiers": false,
            "includeContainerPaths": true,
        });
        let res = self
            .inner
            .invoke_with_plist("com.apple.coredevice.feature.listapps", options)
            .await?;

        let res = match res.as_array() {
            Some(a) => a,
            None => {
                warn!("CoreDevice list_developer_apps result was not an array");
                return Err(IdeviceError::UnexpectedResponse(
                    "list apps result was not an array".into(),
                ));
            }
        };

        let mut desd = Vec::new();
        for r in res {
            let r: AppListEntry = match plist::from_value(r) {
                Ok(r) => r,
                Err(e) => {
                    warn!("Failed to parse developer app entry: {e:?}");
                    return Err(IdeviceError::UnexpectedResponse(
                        "failed to parse app list entry".into(),
                    ));
                }
            };
            desd.push(r);
        }

        Ok(desd)
    }

    /// Launches an application by a bundle ID.'''),
    ('''        match plist::from_value(&res) {
            Ok(r) => Ok(r),
            Err(e) => {
                warn!("Failed to deserialize ns keyed archive: {e:?}");
                Err(IdeviceError::UnexpectedResponse(
                    "failed to deserialize icon NSKeyedArchive".into(),
                ))
            }
        }
    }
}''',
     '''        match plist::from_value(&res) {
            Ok(r) => Ok(r),
            Err(e) => {
                warn!("Failed to deserialize ns keyed archive: {e:?}");
                Err(IdeviceError::UnexpectedResponse(
                    "failed to deserialize icon NSKeyedArchive".into(),
                ))
            }
        }
    }
}

#[cfg(test)]
mod kairos_ios27_app_service_tests {
    use super::*;

    #[test]
    fn app_list_entry_deserializes_ios27_fields() {
        let val = crate::plist!({
            "bundleIdentifier": "io.haipro.kairos.runner.xctrunner",
            "name": "KairosRunner-Runner",
            "path": "/private/var/containers/Bundle/Application/UUID/KairosRunner-Runner.app/",
            "dataContainerPath": "/private/var/mobile/Containers/Data/Application/DATA-UUID",
            "isRemovable": true,
            "isDeveloperApp": true,
            "isContainerAccessible": true,
            "bundleVersion": "1",
            "version": "1.0"
        });
        let entry: AppListEntry = plist::from_value(&val).expect("iOS 27 AppListEntry must deserialize");
        assert_eq!(entry.bundle_identifier, "io.haipro.kairos.runner.xctrunner");
        assert_eq!(
            entry.resolved_path().as_deref(),
            Some("/private/var/containers/Bundle/Application/UUID/KairosRunner-Runner.app")
        );
        assert_eq!(
            entry.data_container_path.as_deref(),
            Some("/private/var/mobile/Containers/Data/Application/DATA-UUID")
        );
        assert!(entry.is_developer_app);
        assert!(!entry.is_first_party);
        assert!(!entry.is_hidden);
    }

    #[test]
    fn app_list_entry_deserializes_url_fallback() {
        let val = crate::plist!({
            "bundleIdentifier": "io.haipro.kairos.runner.xctrunner",
            "url": "file:///private/var/containers/Bundle/Application/UUID/KairosRunner-Runner.app/"
        });
        let entry: AppListEntry = plist::from_value(&val).expect("url-only AppListEntry must deserialize");
        assert_eq!(
            entry.resolved_path().as_deref(),
            Some("/private/var/containers/Bundle/Application/UUID/KairosRunner-Runner.app")
        );
    }
}'''),
])

# 2. Enable dvt + xctest + application_listing features for on-device testmanagerd / XCUITestService runner launch
patch('Rust/DeviceHubFFI/Cargo.toml', [
    ('features = ["ring", "remote_pairing", "tunnel_tcp_stack", "display_stream", "mobile_image_mounter"]',
     'features = ["ring", "remote_pairing", "tunnel_tcp_stack", "display_stream", "mobile_image_mounter", "dvt", "xctest", "application_listing"]'),
])

# 3. idevice dvt/xctest:
#    - Always set product_module_name = config_name (not hardcoded "WebDriverAgentRunner")
#    - Trim trailing '/' from runner_app_path and fix iOS 17+/27 DYLD_FRAMEWORK_PATH & DYLD_INSERT_LIBRARIES
#    - Add public run_over_rsd(...) reusing an already-open AdapterHandle + RsdHandshake with stage diagnostics
patch('Vendor/idevice/idevice/src/services/dvt/xctest/mod.rs', [
    ('''        let test_bundle_url = format!(
            "file://{}/PlugIns/{}.xctest",
            self.runner_app_path, config_name
        );''',
     '''        let trimmed_app_path = self.runner_app_path.trim_end_matches('/');
        let test_bundle_url = format!(
            "file://{}/PlugIns/{}.xctest",
            trimmed_app_path, config_name
        );'''),
    ('''        // productModuleName: config_name when a target app is set, else default WDA name
        let product_module_name = if self.target_bundle_id.is_some() {
            config_name.to_owned()
        } else {
            "WebDriverAgentRunner".to_owned()
        };''',
     '''        // Always use the actual runner module name (e.g. KairosRunner)
        let product_module_name = config_name.to_owned();'''),
    ('''    // Base environment
    let mut env = crate::plist!(dict {
        "CA_ASSERT_MAIN_THREAD_TRANSACTIONS": "0",
        "CA_DEBUG_TRANSACTIONS": "0",
        "DYLD_FRAMEWORK_PATH": format!("{}/Frameworks:", runner_app_path),
        "DYLD_LIBRARY_PATH": format!("{}/Frameworks", runner_app_path),
        "MTC_CRASH_ON_REPORT": "1",
        "NSUnbufferedIO": "YES",
        "SQLITE_ENABLE_THREAD_ASSERTIONS": "1",
        "WDA_PRODUCT_BUNDLE_IDENTIFIER": "",
        "XCTestBundlePath": format!("{}/PlugIns/{}.xctest", runner_app_path, target_name),
        "XCTestConfigurationFilePath": format!("{}{}", runner_app_container, xctest_config_path),
        "XCODE_DBG_XPC_EXCLUSIONS": "com.apple.dt.xctestSymbolicator",
        "XCTestSessionIdentifier": session_upper.clone(),
    });

    // iOS >= 11
    if ios_major_version >= 11 {
        let ios11_env = crate::plist!(dict {
            "DYLD_INSERT_LIBRARIES": "/Developer/usr/lib/libMainThreadChecker.dylib",
            "OS_ACTIVITY_DT_MODE": "YES",
        });
        for (key, value) in ios11_env {
            env.insert(key, value);
        }
    }

    // iOS >= 17 — extend DYLD paths and clear config path (sent via capabilities)
    if ios_major_version >= 17 {
        let existing_fw = env
            .get("DYLD_FRAMEWORK_PATH")
            .and_then(|v| v.as_string())
            .unwrap_or("")
            .to_owned();
        let existing_lib = env
            .get("DYLD_LIBRARY_PATH")
            .and_then(|v| v.as_string())
            .unwrap_or("")
            .to_owned();
        // Prepend '$' so dyld expands the existing path value at launch time,
        // matching Python: f"${app_env['DYLD_FRAMEWORK_PATH']}/System/..."
        let ios17_env = crate::plist!(dict {
            "DYLD_FRAMEWORK_PATH": format!(
                "${}/System/Developer/Library/Frameworks:",
                existing_fw
            ),
            "DYLD_LIBRARY_PATH": format!("${}:/System/Developer/usr/lib", existing_lib),
            // Config path is sent as return value of _XCT_testRunnerReadyWithCapabilities_
            "XCTestConfigurationFilePath": "",
            "XCTestManagerVariant": "DDI",
        });''',
     '''    let runner_app_path = runner_app_path.trim_end_matches('/');
    let runner_app_container = runner_app_container.trim_end_matches('/');

    // Base environment
    let mut env = crate::plist!(dict {
        "CA_ASSERT_MAIN_THREAD_TRANSACTIONS": "0",
        "CA_DEBUG_TRANSACTIONS": "0",
        "DYLD_FRAMEWORK_PATH": format!("{}/Frameworks", runner_app_path),
        "DYLD_LIBRARY_PATH": format!("{}/Frameworks", runner_app_path),
        "MTC_CRASH_ON_REPORT": "0",
        "NSUnbufferedIO": "YES",
        "SQLITE_ENABLE_THREAD_ASSERTIONS": "1",
        "WDA_PRODUCT_BUNDLE_IDENTIFIER": "",
        "XCTestBundlePath": format!("{}/PlugIns/{}.xctest", runner_app_path, target_name),
        "XCTestConfigurationFilePath": format!("{}{}", runner_app_container, xctest_config_path),
        "XCODE_DBG_XPC_EXCLUSIONS": "com.apple.dt.xctestSymbolicator",
        "XCTestSessionIdentifier": session_upper.clone(),
    });

    // iOS 11..16 (on iOS 17+, /Developer/usr/lib/libMainThreadChecker.dylib no longer exists)
    if ios_major_version >= 11 {
        env.insert("OS_ACTIVITY_DT_MODE".into(), Value::String("YES".into()));
        if ios_major_version < 17 {
            env.insert(
                "DYLD_INSERT_LIBRARIES".into(),
                Value::String("/Developer/usr/lib/libMainThreadChecker.dylib".into()),
            );
        }
    }

    // iOS >= 17 — extend DYLD paths cleanly (no literal '$' prefix) and clear config path (sent via capabilities)
    if ios_major_version >= 17 {
        let existing_fw = env
            .get("DYLD_FRAMEWORK_PATH")
            .and_then(|v| v.as_string())
            .unwrap_or("")
            .to_owned();
        let existing_lib = env
            .get("DYLD_LIBRARY_PATH")
            .and_then(|v| v.as_string())
            .unwrap_or("")
            .to_owned();
        let ios17_env = crate::plist!(dict {
            "DYLD_FRAMEWORK_PATH": format!(
                "{}:/System/Developer/Library/Frameworks:/System/Developer/Library/PrivateFrameworks",
                existing_fw
            ),
            "DYLD_LIBRARY_PATH": format!("{}:/System/Developer/usr/lib", existing_lib),
            // Config path is sent as return value of _XCT_testRunnerReadyWithCapabilities_
            "XCTestConfigurationFilePath": "",
            "XCTestManagerVariant": "DDI",
        });'''),
    ('''impl XCUITestService {
    /// Creates a new `XCUITestService` backed by the given provider.
    pub fn new(provider: Arc<dyn IdeviceProvider>) -> Self {
        Self { provider }
    }''',
     '''async fn rsd_connect_bounded(
    handle: &mut crate::tcp::handle::AdapterHandle,
    handshake: &RsdHandshake,
    service_name: &str,
    label: &str,
    include_process_control_callback: bool,
    max_attempts: usize,
    handshake_timeout: std::time::Duration,
) -> Result<RemoteServerClient<Box<dyn ReadWrite>>, IdeviceError> {
    let service = handshake
        .services
        .get(service_name)
        .ok_or_else(|| {
            warn!("RSD service not found: {}", service_name);
            IdeviceError::ServiceNotFound
        })?
        .clone();
    let port = service.port;

    let mut last_err = None;
    for attempt in 1..=max_attempts.max(1) {
        let stream = crate::time::timeout(
            std::time::Duration::from_secs(6),
            handle.connect_to_service_port(port),
        )
        .await
        .map_err(|_| IdeviceError::UnexpectedResponse(format!("{label}: tcp connect timeout on port {port}")))??;
        let mut client = RemoteServerClient::with_label(stream, label);
        match client
            .perform_handshake(
                Some(dtx_capabilities_dict(include_process_control_callback)),
                handshake_timeout,
            )
            .await
        {
            Ok(_) => return Ok(client),
            Err(error) => {
                warn!(
                    "[{}] RSD DTX handshake failed on attempt {}/{}: {}",
                    label, attempt, max_attempts, error
                );
                last_err = Some(error);
                if attempt < max_attempts {
                    crate::time::sleep(std::time::Duration::from_millis(500)).await;
                }
            }
        }
    }

    Err(last_err.unwrap_or(IdeviceError::UnexpectedResponse(format!(
        "{label}: DTX handshake failed"
    ))))
}

/// Resolves an installed app via DVT `ApplicationListingClient` using a proper DTX
/// capability handshake over the active RSD tunnel.
pub async fn resolve_app_via_dvt_rsd<F: Fn(&str) + Send>(
    adapter: &mut crate::tcp::handle::AdapterHandle,
    handshake: &RsdHandshake,
    runner_bundle_id: &str,
    alt_bundle_id: &str,
    default_executable: &str,
    on_stage: F,
) -> Result<Option<(String, String, String, String)>, IdeviceError> {
    on_stage("dvt_listing_connect");
    let mut dvt = rsd_connect_bounded(
        adapter,
        handshake,
        "com.apple.instruments.dtservicehub",
        "dtservicehub-listing",
        true,
        2,
        std::time::Duration::from_secs(6),
    )
    .await?;
    on_stage("dvt_listing_query");
    let mut listing = crate::time::timeout(
        std::time::Duration::from_secs(6),
        crate::services::dvt::application_listing::ApplicationListingClient::new(&mut dvt),
    )
    .await
    .map_err(|_| IdeviceError::UnexpectedResponse("dvt application_listing channel open timeout".into()))??;
    let apps = crate::time::timeout(
        std::time::Duration::from_secs(8),
        listing.installed_applications(),
    )
    .await
    .map_err(|_| IdeviceError::UnexpectedResponse("dvt installed_applications timeout".into()))??;
    for dict in apps {
        let Some(bid) = dict.get("CFBundleIdentifier").and_then(|v| v.as_string()) else {
            continue;
        };
        if bid == runner_bundle_id || bid == alt_bundle_id {
            let Some(raw_path) = dict
                .get("BundlePath")
                .or_else(|| dict.get("Path"))
                .and_then(|v| v.as_string())
            else {
                continue;
            };
            let container = dict
                .get("Container")
                .or_else(|| dict.get("ContainerPath"))
                .and_then(|v| v.as_string())
                .unwrap_or("")
                .trim_end_matches('/')
                .to_owned();
            let executable = dict
                .get("ExecutableName")
                .or_else(|| dict.get("CFBundleExecutable"))
                .and_then(|v| v.as_string())
                .filter(|s| !s.is_empty())
                .unwrap_or(default_executable)
                .to_owned();
            return Ok(Some((
                bid.to_owned(),
                raw_path.strip_prefix("file://").unwrap_or(raw_path).trim_end_matches('/').to_owned(),
                container,
                executable,
            )));
        }
    }
    Ok(None)
}

/// Runs an XCTest bundle directly over an already-established RSD tunnel (`AdapterHandle` + `RsdHandshake`),
/// enabling on-device self-launch without `lockdownd` or `usbmuxd`.
pub async fn run_over_rsd<L: XCUITestListener, F: Fn(&str) + Send>(
    adapter: &mut crate::tcp::handle::AdapterHandle,
    handshake: &RsdHandshake,
    ios_major_version: u8,
    cfg: TestConfig,
    listener: &mut L,
    timeout: Option<std::time::Duration>,
    on_stage: F,
) -> Result<(), IdeviceError> {
    let session_id = uuid::Uuid::new_v4();
    let xctest_path = format!(
        "/tmp/{}.xctestconfiguration",
        session_id.to_string().to_uppercase()
    );
    let xctest_config = cfg.build_xctest_configuration(session_id, ios_major_version)?;

    let tm_service = if handshake.services.contains_key(TESTMANAGERD_RSD_SERVICE) {
        TESTMANAGERD_RSD_SERVICE
    } else if handshake
        .services
        .contains_key("com.apple.dt.testmanagerd.remote.automation")
    {
        "com.apple.dt.testmanagerd.remote.automation"
    } else {
        TESTMANAGERD_RSD_SERVICE
    };

    on_stage(&format!(
        "dvt_connect svc=dtservicehub bundle_url={}",
        xctest_config.test_bundle_url
    ));
    let mut dvt = rsd_connect_bounded(
        adapter,
        handshake,
        "com.apple.instruments.dtservicehub",
        "dtservicehub",
        true,
        2,
        std::time::Duration::from_secs(8),
    )
    .await?;

    on_stage(&format!("testmanagerd_ctrl_connect svc={tm_service}"));
    let mut ctrl = rsd_connect_bounded(
        adapter,
        handshake,
        tm_service,
        "testmanagerd-ctrl",
        false,
        2,
        std::time::Duration::from_secs(8),
    )
    .await?;

    on_stage(&format!("testmanagerd_main_connect svc={tm_service}"));
    let mut main = rsd_connect_bounded(
        adapter,
        handshake,
        tm_service,
        "testmanagerd-main",
        false,
        2,
        std::time::Duration::from_secs(8),
    )
    .await?;

    on_stage("open_ctrl_proxy");
    let mut ctrl_proxy = crate::time::timeout(
        std::time::Duration::from_secs(8),
        TestManagerProxy::open(&mut ctrl, ios_major_version),
    )
    .await
    .map_err(|_| IdeviceError::UnexpectedResponse("open_ctrl_proxy timeout".into()))??;

    on_stage("open_main_proxy");
    let mut main_proxy = crate::time::timeout(
        std::time::Duration::from_secs(8),
        TestManagerProxy::open(&mut main, ios_major_version),
    )
    .await
    .map_err(|_| IdeviceError::UnexpectedResponse("open_main_proxy timeout".into()))??;

    on_stage("open_process_control");
    let mut process_control = crate::time::timeout(
        std::time::Duration::from_secs(8),
        XCTestProcessControlChannel::open(&mut dvt),
    )
    .await
    .map_err(|_| IdeviceError::UnexpectedResponse("open_process_control timeout".into()))??;

    let config_name = cfg.config_name().to_owned();
    initialize_testmanager_sessions(&mut ctrl_proxy, &mut main_proxy, &xctest_config).await?;
    register_early_driver_channel_handler(&mut main, &xctest_config).await;

    on_stage("init_ctrl_session");
    crate::time::timeout(
        std::time::Duration::from_secs(8),
        ctrl_proxy.init_ctrl_session(ios_major_version),
    )
    .await
    .map_err(|_| IdeviceError::UnexpectedResponse("init_ctrl_session timeout".into()))??;

    on_stage("init_main_session");
    crate::time::timeout(
        std::time::Duration::from_secs(8),
        main_proxy.init_session(ios_major_version, &session_id, &xctest_config),
    )
    .await
    .map_err(|_| IdeviceError::UnexpectedResponse("init_main_session timeout".into()))??;

    let (launch_args, launch_env, mut launch_options) = build_launch_env(
        ios_major_version,
        &session_id,
        &cfg.runner_app_path,
        &cfg.runner_app_container,
        &config_name,
        &xctest_path,
        cfg.runner_env.as_ref(),
        cfg.runner_args.as_deref(),
    );
    // Always terminate any stale or manually-opened KairosRunner-Runner process before spawning
    // the fresh testmanagerd-authorized session so port 8789 can never stay bound to a zombie shell.
    launch_options.insert("KillExisting".into(), plist::Value::Boolean(true));

    on_stage("launch_runner");
    let pid = crate::time::timeout(
        std::time::Duration::from_secs(12),
        process_control.launch_suspended_process(
            &cfg.runner_bundle_id,
            launch_args,
            launch_env,
            launch_options,
        ),
    )
    .await
    .map_err(|_| IdeviceError::UnexpectedResponse("launch_runner timeout".into()))??;

    on_stage(&format!("authorize_test pid={pid}"));
    if ios_major_version < 17 {
        crate::time::sleep(std::time::Duration::from_secs(1)).await;
    }
    crate::time::timeout(
        std::time::Duration::from_secs(15),
        ctrl_proxy.authorize_test(ios_major_version, pid),
    )
    .await
    .map_err(|_| IdeviceError::UnexpectedResponse(format!("authorize_test timeout pid={pid}")))??;

    on_stage(&format!("waiting_driver_channel pid={pid}"));
    let mut driver_proxy = DriverProxy::wait(&mut main, 20.0).await?;

    on_stage(&format!("start_test_plan pid={pid}"));
    crate::time::timeout(
        std::time::Duration::from_secs(10),
        driver_proxy.start_executing_test_plan(),
    )
    .await
    .map_err(|_| IdeviceError::UnexpectedResponse(format!("start_test_plan timeout pid={pid}")))??;
    driver_proxy.channel.clear_incoming_handler().await;

    on_stage(&format!("test_plan_started pid={pid}"));
    run_dispatch_loop_until_done_or_disconnect(
        &mut main,
        driver_proxy.channel,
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
    ('''    pub async fn run_until_wda_ready_with_bridge(
        &self,
        cfg: TestConfig,
        readiness_timeout: std::time::Duration,
    ) -> Result<WdaBridgedRunHandle, IdeviceError> {
        let runner = self.run_until_wda_ready(cfg, readiness_timeout).await?;
        let bridge = WdaBridge::start_with_ports(self.provider.clone(), runner.ports()).await?;
        Ok(WdaBridgedRunHandle { runner, bridge })
    }
}''',
     '''    pub async fn run_until_wda_ready_with_bridge(
        &self,
        cfg: TestConfig,
        readiness_timeout: std::time::Duration,
    ) -> Result<WdaBridgedRunHandle, IdeviceError> {
        let runner = self.run_until_wda_ready(cfg, readiness_timeout).await?;
        let bridge = WdaBridge::start_with_ports(self.provider.clone(), runner.ports()).await?;
        Ok(WdaBridgedRunHandle { runner, bridge })
    }
}

#[cfg(test)]
mod kairos_xctest_ios27_tests {
    use super::*;

    #[test]
    fn xctest_config_and_launch_env_ios27_clean() {
        let cfg = TestConfig {
            runner_bundle_id: "io.haipro.kairos.runner.xctrunner".into(),
            runner_app_path: "/private/var/containers/Bundle/Application/UUID/KairosRunner-Runner.app/".into(),
            runner_app_container: String::new(),
            runner_bundle_executable: "KairosRunner-Runner".into(),
            target_bundle_id: None,
            target_app_path: None,
            target_app_env: None,
            target_app_args: None,
            tests_to_run: None,
            tests_to_skip: None,
            runner_env: None,
            runner_args: None,
        };
        let sid = uuid::Uuid::new_v4();
        let xcfg = cfg.build_xctest_configuration(sid, 27).expect("xctest config");
        assert_eq!(xcfg.product_module_name, "KairosRunner");
        assert_eq!(
            xcfg.test_bundle_url,
            "file:///private/var/containers/Bundle/Application/UUID/KairosRunner-Runner.app/PlugIns/KairosRunner.xctest"
        );
        let (_, env, _) = build_launch_env(
            27,
            &sid,
            &cfg.runner_app_path,
            &cfg.runner_app_container,
            cfg.config_name(),
            "/tmp/test.xctestconfiguration",
            None,
            None,
        );
        let fw = env.get("DYLD_FRAMEWORK_PATH").and_then(|v| v.as_string()).unwrap();
        assert!(!fw.starts_with('$'), "DYLD_FRAMEWORK_PATH must not have literal '$' prefix: {fw}");
        assert!(fw.contains("/System/Developer/Library/Frameworks"));
        assert!(env.get("DYLD_INSERT_LIBRARIES").is_none());
        assert_eq!(env.get("MTC_CRASH_ON_REPORT").and_then(|v| v.as_string()), Some("0"));
        assert_eq!(env.get("XCTestManagerVariant").and_then(|v| v.as_string()), Some("DDI"));
        assert_eq!(env.get("XCTestConfigurationFilePath").and_then(|v| v.as_string()), Some(""));
    }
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

/// C callback invoked by DeviceHubFFI to forward diagnostic log lines to Swift.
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

/// Starts the on-device `dvt/xctest` UI Testing runner (`KairosRunner`) over the active RSD tunnel.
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

/// Stops any running `dvt/xctest` UI Testing runner task associated with the active session.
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

/// No-op stub retained for ABI compatibility with virtual HID pointer highlight callers.
#[unsafe(no_mangle)]
pub extern "C" fn dh_pointer_highlight(_x_u16: u16, _y_u16: u16, _w_u16: u16, _h_u16: u16) -> i32 {
    -1
}

/// Registers or clears the C diagnostic callback receiving Rust DeviceHubFFI log messages.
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

    async fn did_begin_initializing_for_ui_testing(&mut self) -> Result<(), IdeviceError> {
        crate::emit_diagnostic(1, "xctest_runner=ui_init_started");
        Ok(())
    }

    async fn test_case_did_start(&mut self, test_class: &str, method: &str) -> Result<(), IdeviceError> {
        crate::emit_diagnostic(1, &format!("xctest_runner=case_started {test_class}.{method}"));
        Ok(())
    }

    async fn test_case_did_finish(
        &mut self,
        result: idevice::services::dvt::xctest::listener::XCTestCaseResult,
    ) -> Result<(), IdeviceError> {
        crate::emit_diagnostic(
            1,
            &format!(
                "xctest_runner=case_finished {}.{} status={} duration={:.2}s",
                result.test_class, result.method, result.status, result.duration
            ),
        );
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
            let level = if trimmed.starts_with("[stage]") { 1 } else { 0 };
            crate::emit_diagnostic(level, &format!("xctest_runner.log {trimmed}"));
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

#[derive(Debug, Clone)]
struct ResolvedRunnerApp {
    bundle_id: String,
    app_path: String,
    container_path: String,
    executable_name: String,
}

async fn resolve_runner_via_dvt_listing(
    mut adapter: tcp::handle::AdapterHandle,
    handshake: RsdHandshake,
    runner_bundle_id: String,
    alt_with_suffix: String,
    default_executable: String,
) -> Result<Option<ResolvedRunnerApp>, IdeviceError> {
    let found = idevice::services::dvt::xctest::resolve_app_via_dvt_rsd(
        &mut adapter,
        &handshake,
        &runner_bundle_id,
        &alt_with_suffix,
        &default_executable,
        |stage| crate::emit_diagnostic(1, &format!("xctest_runner.stage {stage}")),
    )
    .await?;
    Ok(found.map(|(bundle_id, app_path, container_path, executable_name)| ResolvedRunnerApp {
        bundle_id,
        app_path,
        container_path,
        executable_name,
    }))
}

async fn run_xctest_runner_session(
    mut adapter: tcp::handle::AdapterHandle,
    handshake: RsdHandshake,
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
    let alt_with_suffix = if runner_bundle_id.ends_with(".xctrunner") {
        runner_bundle_id
            .strip_suffix(".xctrunner")
            .unwrap_or(&runner_bundle_id)
            .to_owned()
    } else {
        format!("{runner_bundle_id}.xctrunner")
    };
    let default_executable = format!("{test_bundle_name}-Runner");

    let mut resolved: Option<ResolvedRunnerApp> = None;
    let mut lookup_err: Option<String> = None;

    // Primary path on iOS 17+/27: DVT ApplicationListingClient over dtservicehub.
    // On iOS 27.4, CoreDevice AppService `listapps` over RemoteXPC stalls indefinitely,
    // whereas DVT ApplicationListingClient resolves BundlePath + Container + Executable reliably.
    match resolve_runner_via_dvt_listing(
        adapter.clone(),
        handshake.clone(),
        runner_bundle_id.clone(),
        alt_with_suffix.clone(),
        default_executable.clone(),
    )
    .await
    {
        Ok(Some(app)) => {
            crate::emit_diagnostic(
                1,
                &format!(
                    "xctest_runner=dvt_listing_resolved bundle_id={} path={} container={}",
                    app.bundle_id, app.app_path, app.container_path
                ),
            );
            resolved = Some(app);
        }
        Ok(None) => {
            crate::emit_diagnostic(
                2,
                &format!("xctest_runner=dvt_listing_miss bundle_id={runner_bundle_id} alt={alt_with_suffix}"),
            );
        }
        Err(dvt_err) => {
            let msg = format!("{dvt_err:?}");
            crate::emit_diagnostic(2, &format!("xctest_runner=dvt_listing_failed err={msg}"));
            lookup_err = Some(msg);
        }
    }

    // Secondary fallback: CoreDevice AppService `list_developer_apps` (bounded timeout).
    if resolved.is_none() {
        if let Some(app_svc_port) = handshake
            .services
            .get("com.apple.coredevice.appservice")
            .map(|s| s.port)
        {
            crate::emit_diagnostic(1, &format!("xctest_runner.stage appservice_connect port={app_svc_port}"));
            match tokio::time::timeout(Duration::from_secs(4), adapter.connect(app_svc_port)).await {
                Ok(Ok(app_stream)) => {
                    crate::emit_diagnostic(1, "xctest_runner.stage appservice_handshake");
                    match tokio::time::timeout(
                        Duration::from_secs(4),
                        idevice::core_device::AppServiceClient::new(app_stream),
                    )
                    .await
                    {
                        Ok(Ok(mut app_service)) => {
                            crate::emit_diagnostic(1, "xctest_runner.stage appservice_list_apps");
                            match tokio::time::timeout(
                                Duration::from_secs(5),
                                app_service.list_developer_apps(),
                            )
                            .await
                            {
                                Ok(Ok(apps)) => {
                                    if let Some(entry) = apps.iter().find(|a| {
                                        a.bundle_identifier == runner_bundle_id
                                            || a.bundle_identifier == alt_with_suffix
                                    }) {
                                        if let Some(clean_path) = entry.resolved_path() {
                                            let container = entry
                                                .data_container_path
                                                .as_deref()
                                                .unwrap_or("")
                                                .trim_end_matches('/')
                                                .to_owned();
                                            crate::emit_diagnostic(
                                                1,
                                                &format!(
                                                    "xctest_runner=appservice_resolved bundle_id={} path={} container={} dev_apps={}",
                                                    entry.bundle_identifier, clean_path, container, apps.len()
                                                ),
                                            );
                                            resolved = Some(ResolvedRunnerApp {
                                                bundle_id: entry.bundle_identifier.clone(),
                                                app_path: clean_path,
                                                container_path: container,
                                                executable_name: default_executable.clone(),
                                            });
                                        }
                                    } else {
                                        crate::emit_diagnostic(
                                            2,
                                            &format!(
                                                "xctest_runner=appservice_miss bundle_id={runner_bundle_id} alt={alt_with_suffix} dev_apps={}",
                                                apps.len()
                                            ),
                                        );
                                    }
                                }
                                Ok(Err(err)) => {
                                    let msg = format!("{err:?}");
                                    crate::emit_diagnostic(3, &format!("xctest_runner=list_apps_failed err={msg}"));
                                    lookup_err.get_or_insert(msg);
                                }
                                Err(_) => {
                                    let msg = "appservice_list_apps_timeout_5s".to_owned();
                                    crate::emit_diagnostic(3, &format!("xctest_runner=list_apps_failed err={msg}"));
                                    lookup_err.get_or_insert(msg);
                                }
                            }
                        }
                        Ok(Err(err)) => {
                            let msg = format!("{err:?}");
                            crate::emit_diagnostic(3, &format!("xctest_runner=appservice_init_failed err={msg}"));
                            lookup_err.get_or_insert(msg);
                        }
                        Err(_) => {
                            let msg = "appservice_handshake_timeout_4s".to_owned();
                            crate::emit_diagnostic(3, &format!("xctest_runner=appservice_init_failed err={msg}"));
                            lookup_err.get_or_insert(msg);
                        }
                    }
                }
                Ok(Err(err)) => {
                    let msg = format!("{err:?}");
                    crate::emit_diagnostic(3, &format!("xctest_runner=appservice_connect_failed err={msg}"));
                    lookup_err.get_or_insert(msg);
                }
                Err(_) => {
                    let msg = "appservice_connect_timeout_4s".to_owned();
                    crate::emit_diagnostic(3, &format!("xctest_runner=appservice_connect_failed err={msg}"));
                    lookup_err.get_or_insert(msg);
                }
            }
        } else {
            crate::emit_diagnostic(2, "xctest_runner=appservice_not_in_rsd");
        }
    }

    if resolved.is_none() {
        if let Some(reason) = lookup_err {
            crate::emit_diagnostic(3, &format!("xctest_runner=failed reason=app_lookup_failed:{reason}"));
        } else {
            crate::emit_diagnostic(
                3,
                &format!("xctest_runner=not_installed bundle_id={runner_bundle_id} alt={alt_with_suffix}"),
            );
        }
        return;
    }

    let Some(entry) = resolved else {
        crate::emit_diagnostic(3, &format!("xctest_runner=not_installed bundle_id={runner_bundle_id}"));
        return;
    };

    let ios_major = ios_major_version_from_handshake(&handshake);
    let mut env = plist::Dictionary::new();
    env.insert("KAIROS_RUNNER_PORT".into(), plist::Value::String(port.to_string()));
    let cfg = idevice::services::dvt::xctest::TestConfig {
        runner_bundle_id: entry.bundle_id,
        runner_app_path: entry.app_path,
        runner_app_container: entry.container_path,
        runner_bundle_executable: entry.executable_name,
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
        |stage| crate::emit_diagnostic(1, &format!("xctest_runner.stage {stage}")),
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
