#!/bin/bash
# Derived from cell-use / skydive-ios (Scripts/build-glide-pairing.sh), Apache-2.0.
# Copyright 2026 Raynan Wuyep and cell-use contributors. See Licenses/cell-use-NOTICE.txt.
# Modified for Kairos (2026-12-18): runs from Scripts/devicehub/ against the repo-root .build/.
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
    for before,after in changes:
        assert s.count(before)==1, before
        s = s.replace(before,after)
    p.write_text(s)
patch('Vendor/idevice/idevice/src/services/core_device/mod.rs', [
('const CORE_SERVICE_VERSION: &str = "443.18";', 'const CORE_SERVICE_VERSION: &str = "651.32";'),
])
patch('Rust/DeviceHubFFI/Cargo.toml', [
('features = ["ring", "remote_pairing", "tunnel_tcp_stack", "display_stream", "mobile_image_mounter"]',
 'features = ["ring", "remote_pairing", "tunnel_tcp_stack", "display_stream", "mobile_image_mounter", "dvt"]'),
])
patch('Vendor/idevice/idevice/src/remote_pairing/responder.rs', [
('    inner: R,\n    host_info: PairableHostInfo,','    inner: R,\n    pending_code: Option<Zeroizing<String>>,\n    host_info: PairableHostInfo,'),
('            sequence_number: 0,','            pending_code: None,\n            sequence_number: 0,'),
('    pub fn new(inner: R, host_info: PairableHostInfo) -> Self {','''    pub fn new_code() -> Zeroizing<String> {
        Zeroizing::new(format!("{:06}", rand::rng().random_range(0..1_000_000)))
    }

    pub fn with_code(mut self, code: Zeroizing<String>) -> Self {
        self.pending_code = Some(code);
        self
    }

    pub fn new(inner: R, host_info: PairableHostInfo) -> Self {'''),
('let pin = format!("{:06}", rand::rng().random_range(0..1_000_000));','let pin = self.pending_code.take().unwrap_or_else(Self::new_code);'),
('deliver_pin_before_m2(pin, pin_callback,','deliver_pin_before_m2(pin.to_string(), pin_callback,')])
patch('Rust/DeviceHubFFI/src/protocol.rs',[
('    let deadline = tokio::time::sleep(Duration::from_secs(120));\n    tokio::pin!(deadline);\n',''),
("                _ = &mut deadline => break 'probe Ok(()),\n",""),
('            tokio::time::sleep(Duration::from_secs(1)).await;\n            Ok::<(), PublicFailure>(())','            tokio::time::sleep(Duration::from_millis(65)).await;\n            Ok::<(), PublicFailure>(())'),
('                     ControlCommand::ReleaseAllInput)','''                     ControlCommand::HardwareButton(crate::model::HardwareButtonIntent {
                         button: DhHardwareButton::Home, phase: DhButtonPhase::Tap
                     }) | ControlCommand::ReleaseAllInput)'''),
('    let screenshot = stage(\n        SCREENSHOT_TIMEOUT,','''    let active_display_id = query_active_display_unique_id(provider, handshake).await;
    read_probe_frame(&mut screenshot_client, active_display_id.as_deref(), emitter).await
}

fn pick_active_display_unique_id(value: &plist::Value) -> Option<String> {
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

    let displays = find_displays(value)?;
    let mut best_active: Option<String> = None;
    let mut best_lit: Option<String> = None;
    let mut best_primary: Option<String> = None;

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

        if active && backlight_on {
            return Some(uid);
        }
        if active && best_active.is_none() {
            best_active = Some(uid.clone());
        }
        if backlight_on && best_lit.is_none() {
            best_lit = Some(uid.clone());
        }
        if primary && best_primary.is_none() {
            best_primary = Some(uid);
        }
    }

    best_active.or(best_lit).or(best_primary)
}

/// Keeps a CoreDevice `displayservice` audio+video media stream alive during PNG probe mode.
/// iOS's `dtuhidd` (`UniversalHidServiceClient`) silently drops ALL synthetic touch and keyboard
/// HID reports unless a displayservice media stream is active. The RTP payload itself is discarded.
struct HidAuthMediaStream {
    client: DisplayServiceClient<Box<dyn idevice::ReadWrite>>,
    _audio_udp: tcp::handle::UdpSocketHandle,
    _video_udp: tcp::handle::UdpSocketHandle,
}

async fn start_hid_auth_media_stream(
    adapter: &mut tcp::handle::AdapterHandle,
    handshake: &mut RsdHandshake,
) -> Option<HidAuthMediaStream> {
    if !handshake.services.contains_key(DISPLAY_SERVICE) {
        return None;
    }
    let mut display = stage(
        MEDIA_START_TIMEOUT,
        display_service_connection_failed(),
        DisplayServiceClient::connect_rsd(adapter, handshake),
    )
    .await
    .ok()?;
    let audio_udp = adapter.bind_udp(0).await.ok()?;
    let video_udp = adapter.bind_udp(0).await.ok()?;
    let receiver_ip = adapter.host_ip().to_string();
    let sender_ip = adapter.peer_ip().to_string();
    let call_info = CallInfoBlob {
        call_id: 0,
        client_version: 1,
        device_type: "Mac17,7".into(),
        framework_version: "2205.3.1".into(),
        os_version: "25F71".into(),
        device_name: None,
        audio_device_uid: None,
    };
    let client_session_id = uuid::Uuid::new_v4();
    let audio_call_id = uuid::Uuid::new_v4().to_string().to_uppercase();
    let audio_offer = build_screen_audio_offer(&audio_call_id, &call_info).ok()?;
    let audio_parameters = build_start_audio_parameters(
        &receiver_ip,
        audio_udp.local_port(),
        &sender_ip,
        AUDIO_SENDER_PORT,
        audio_offer,
        CLIENT_SUPPORTED_FEATURES,
        client_session_id,
    );
    let _ = tokio::time::timeout(
        MEDIA_START_TIMEOUT,
        display.start_media_stream(audio_parameters),
    )
    .await
    .ok()?
    .ok()?;

    // Try primary display (1) first, then secondary/inner display (2) and default (0)
    // so unfolded foldable devices (e.g. iPhone Duo LCD-1) also authenticate dtuhidd.
    for display_id in [PRIMARY_DISPLAY_ID, 2, 0] {
        let video_call_id = uuid::Uuid::new_v4().to_string().to_uppercase();
        let our_video_ssrc = nonzero_video_ssrc(uuid::Uuid::new_v4());
        let Ok(video_offer) =
            build_userspace_video_offer(&video_call_id, &call_info, our_video_ssrc)
        else {
            continue;
        };
        let video_parameters = build_start_video_parameters(
            &receiver_ip,
            video_udp.local_port(),
            &sender_ip,
            VIDEO_SENDER_PORT,
            video_offer,
            CLIENT_SUPPORTED_FEATURES,
            display_id,
            client_session_id,
        );
        if let Ok(Ok(_)) = tokio::time::timeout(
            MEDIA_START_TIMEOUT,
            display.start_media_stream(video_parameters),
        )
        .await
        {
            return Some(HidAuthMediaStream {
                client: display,
                _audio_udp: audio_udp,
                _video_udp: video_udp,
            });
        }
    }
    let _ = tokio::time::timeout(Duration::from_secs(2), display.stop_media_stream()).await;
    None
}

async fn query_active_display_unique_id(
    provider: &mut impl RsdProvider,
    handshake: &RsdHandshake,
) -> Option<String> {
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
    pick_active_display_unique_id(&output)
}

async fn read_probe_frame(
    screenshot_client: &mut ScreenCaptureServiceClient<Box<dyn idevice::ReadWrite>>,
    display_unique_id: Option<&str>,
    emitter: &EventEmitter,
) -> Result<crate::png::PngDimensions, PublicFailure> {
    let screenshot = stage(
        SCREENSHOT_TIMEOUT,'''),
('        screenshot_client.take_screenshot(None, ImageFormat::Png),',
 '        screenshot_client.take_screenshot(display_unique_id, ImageFormat::Png),'),
('    emitter.screenshot(screenshot, dimensions)?;\n    Ok(dimensions)\n}', '''    emitter.screenshot(screenshot, dimensions)?;
    Ok(dimensions)
}

async fn read_dvt_probe_frame(
    provider: &mut impl RsdProvider,
    handshake: &mut RsdHandshake,
    emitter: &EventEmitter,
) -> Result<crate::png::PngDimensions, PublicFailure> {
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
    emitter.screenshot(screenshot, dimensions)?;
    Ok(dimensions)
}'''),
("    let mut universal_hid = stage(INPUT_TIMEOUT, input_service_connection_failed(),",
 """    // Open a displayservice media stream BEFORE enabling HID input so iOS's `dtuhidd`
    // authentication gate allows synthetic touch & keyboard reports through.
    let mut hid_auth_stream = start_hid_auth_media_stream(adapter, handshake).await;
    let mut universal_hid = stage(INPUT_TIMEOUT, input_service_connection_failed(),"""),
("    let initial_orientation = stage(INPUT_TIMEOUT, orientation_state_failed(),\n        orientation.current_orientation()).await?;",
 "    let mut current_orientation = stage(INPUT_TIMEOUT, orientation_state_failed(),\n        orientation.current_orientation()).await?;"),
("            update_geometry_orientation(&mut geometry, &initial_orientation)?;",
 "            update_geometry_orientation(&mut geometry, &current_orientation)?;"),
("    let result = 'probe: loop {", """    // Prefer CoreDevice screencaptureservice targeting the currently active display
    // (critical on foldable iPhone Duo where primary LCD is off while inner LCD-1 is active),
    // and seamlessly fall back to DVT screenshot service if CoreDevice rejects capture.
    let mut screen = open_screenshot_service(readiness, adapter, handshake).await.ok();
    let mut active_display_id = query_active_display_unique_id(adapter, handshake).await;
    let mut frame_counter: u32 = 0;
    let mut consecutive_capture_failures: u32 = 0;
    let result = 'probe: loop {
        if frame_counter > 0 && frame_counter % 25 == 0 {
            if let Ok(refreshed_ori) = orientation.current_orientation().await {
                current_orientation = refreshed_ori;
            }
        }"""),
("    cleanup_inputs(&mut cleanup, &mut universal_hid, keyboard_service_id, &mut indigo_hid).await;\n    result",
 """    cleanup_inputs(&mut cleanup, &mut universal_hid, keyboard_service_id, &mut indigo_hid).await;
    if let Some(mut auth_stream) = hid_auth_stream.take() {
        let _ = tokio::time::timeout(Duration::from_secs(2), auth_stream.client.stop_media_stream()).await;
    }
    result"""),
('            let dimensions = capture_screenshot(readiness, adapter, handshake, emitter).await?;', '''            if frame_counter > 0 && frame_counter % 25 == 0 {
                if let Some(refreshed) = query_active_display_unique_id(adapter, handshake).await {
                    active_display_id = Some(refreshed);
                }
            }
            frame_counter = frame_counter.wrapping_add(1);
            let maybe_dimensions: Option<crate::png::PngDimensions> = match screen.as_mut() {
                Some(client) => match read_probe_frame(client, active_display_id.as_deref(), emitter).await {
                    Ok(frame) => {
                        consecutive_capture_failures = 0;
                        Some(frame)
                    }
                    Err(_) => {
                        // Refresh active display ID and reconnect CoreDevice once, then fall back to DVT.
                        active_display_id = query_active_display_unique_id(adapter, handshake).await;
                        screen = open_screenshot_service(readiness, adapter, handshake).await.ok();
                        let core_retry = match screen.as_mut() {
                            Some(client) => read_probe_frame(client, active_display_id.as_deref(), emitter).await,
                            None => Err(screenshot_service_connection_failed()),
                        };
                        match core_retry {
                            Ok(frame) => {
                                consecutive_capture_failures = 0;
                                Some(frame)
                            }
                            Err(_) => {
                                screen = None;
                                match read_dvt_probe_frame(adapter, handshake, emitter).await {
                                    Ok(frame) => {
                                        consecutive_capture_failures = 0;
                                        Some(frame)
                                    }
                                    Err(err) => {
                                        consecutive_capture_failures = consecutive_capture_failures.saturating_add(1);
                                        if consecutive_capture_failures >= 5 {
                                            Err(err)?
                                        }
                                        tokio::time::sleep(Duration::from_millis(250)).await;
                                        screen = open_screenshot_service(readiness, adapter, handshake).await.ok();
                                        None
                                    }
                                }
                            }
                        }
                    }
                },
                None => match read_dvt_probe_frame(adapter, handshake, emitter).await {
                    Ok(frame) => {
                        consecutive_capture_failures = 0;
                        Some(frame)
                    }
                    Err(err) => {
                        consecutive_capture_failures = consecutive_capture_failures.saturating_add(1);
                        if consecutive_capture_failures >= 5 {
                            Err(err)?
                        }
                        tokio::time::sleep(Duration::from_millis(250)).await;
                        active_display_id = query_active_display_unique_id(adapter, handshake).await;
                        screen = open_screenshot_service(readiness, adapter, handshake).await.ok();
                        None
                    }
                },
            };
            let Some(dimensions) = maybe_dimensions else {
                return Ok::<(), PublicFailure>(());
            };'''),
('    emitter.listener_ready(port)?;', '''    emitter.listener_ready(port)?;
    let code = PairableHost::<RpPairingSocket<TcpStream>>::new_code();
    emitter.pairing_code(code.to_string())?;'''),
('let mut host = PairableHost::new(socket, host_info);','let mut host = PairableHost::new(socket, host_info).with_code(code);')])
# The dependency in this build directory is the verified snapshot with the change above.
p=Path('Scripts/build-protocol-xcframework.sh')
s=p.read_text().replace('python3 "$REPOSITORY_ROOT/BuildSupport/bootstrap_idevice.py"','')
p.write_text(s)
PY
bash Scripts/build-protocol-xcframework.sh
rsync -a Rust/Artifacts/DeviceHubFFI.xcframework/ ../devicehub/Rust/Artifacts/DeviceHubFFI.xcframework/
