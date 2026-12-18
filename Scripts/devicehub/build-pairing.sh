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
('    let screenshot = stage(\n        SCREENSHOT_TIMEOUT,','''    read_probe_frame(&mut screenshot_client, emitter).await
}

async fn read_probe_frame(
    screenshot_client: &mut ScreenCaptureServiceClient<Box<dyn idevice::ReadWrite>>,
    emitter: &EventEmitter,
) -> Result<crate::png::PngDimensions, PublicFailure> {
    let screenshot = stage(
        SCREENSHOT_TIMEOUT,'''),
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
("    let result = 'probe: loop {", """    // Prefer CoreDevice screencaptureservice, but seamlessly fall back to DVT
    // screenshot service (com.apple.instruments.dtservicehub) if CoreDevice
    // rejects or fails capture (e.g. iOS 27.3 / iPhone Duo unfolded state).
    let mut screen = open_screenshot_service(readiness, adapter, handshake).await.ok();
    let mut consecutive_capture_failures: u32 = 0;
    let result = 'probe: loop {"""),
('            let dimensions = capture_screenshot(readiness, adapter, handshake, emitter).await?;', '''            let maybe_dimensions: Option<crate::png::PngDimensions> = match screen.as_mut() {
                Some(client) => match read_probe_frame(client, emitter).await {
                    Ok(frame) => {
                        consecutive_capture_failures = 0;
                        Some(frame)
                    }
                    Err(_) => {
                        // Reconnect CoreDevice once, then fall back to DVT screenshot channel.
                        screen = open_screenshot_service(readiness, adapter, handshake).await.ok();
                        let core_retry = match screen.as_mut() {
                            Some(client) => read_probe_frame(client, emitter).await,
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
