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

# 2. Enable dvt feature for primary-screen fallback if needed
patch('Rust/DeviceHubFFI/Cargo.toml', [
    ('features = ["ring", "remote_pairing", "tunnel_tcp_stack", "display_stream", "mobile_image_mounter"]',
     'features = ["ring", "remote_pairing", "tunnel_tcp_stack", "display_stream", "mobile_image_mounter", "dvt"]'),
])

# 3. UniversalHidServiceClient: add send_touch_on / tap_on targeting dynamic _ServiceID
patch('Vendor/idevice/idevice/src/services/core_device/hid.rs', [
    ('pub struct UniversalHidServiceClient<R: ReadWrite> {\n    inner: RemoteXpcClient<R>,\n    touch: TouchState,\n    keyboards: BTreeMap<u64, KeyboardState>,\n}',
     'pub struct UniversalHidServiceClient<R: ReadWrite> {\n    inner: RemoteXpcClient<R>,\n    touch: TouchState,\n    last_touch_service_id: u64,\n    keyboards: BTreeMap<u64, KeyboardState>,\n}'),
    ('        Ok(Self {\n            inner,\n            touch: TouchState::default(),\n            keyboards: BTreeMap::new(),\n        })',
     '        Ok(Self {\n            inner,\n            touch: TouchState::default(),\n            last_touch_service_id: DIGITIZER_SURFACE_MAIN_TOUCHSCREEN,\n            keyboards: BTreeMap::new(),\n        })'),
    ('        Self {\n            inner,\n            touch: TouchState::default(),\n            keyboards: BTreeMap::new(),\n        }',
     '        Self {\n            inner,\n            touch: TouchState::default(),\n            last_touch_service_id: DIGITIZER_SURFACE_MAIN_TOUCHSCREEN,\n            keyboards: BTreeMap::new(),\n        }'),
    ('''    pub async fn send_touch(
        &mut self,
        event: TouchEvent,
        timestamp: Option<u64>,
    ) -> Result<(), HidError> {
        let mut next = self.touch;
        let sample = next.transition(event)?;
        self.send_report(
            DIGITIZER_SURFACE_MAIN_TOUCHSCREEN,
            build_touchscreen_report(sample.state, sample.point, timestamp),
        )
        .await?;
        self.touch = next;
        Ok(())
    }''',
     '''    pub async fn send_touch_on(
        &mut self,
        service_id: u64,
        event: TouchEvent,
        timestamp: Option<u64>,
    ) -> Result<(), HidError> {
        let mut next = self.touch;
        let sample = next.transition(event)?;
        self.send_report(
            service_id,
            build_touchscreen_report(sample.state, sample.point, timestamp),
        )
        .await?;
        self.touch = next;
        self.last_touch_service_id = service_id;
        Ok(())
    }

    pub async fn send_touch(
        &mut self,
        event: TouchEvent,
        timestamp: Option<u64>,
    ) -> Result<(), HidError> {
        let service_id = match event {
            TouchEvent::Cancel => self.last_touch_service_id,
            _ => DIGITIZER_SURFACE_MAIN_TOUCHSCREEN,
        };
        self.send_touch_on(service_id, event, timestamp).await
    }

    pub async fn tap_on(&mut self, service_id: u64, x: u16, y: u16) -> Result<(), HidError> {
        let point = TouchPoint::new(x, y);
        self.send_touch_on(service_id, TouchEvent::Down(point), None).await?;
        crate::time::sleep(std::time::Duration::from_millis(50)).await;
        self.send_touch_on(service_id, TouchEvent::Up(point), None).await
    }

    /// Register a virtual Universal Control absolute pointer/mouse HID surface
    /// (Usage Page 0x01 Generic Desktop, Usage 0x02 Mouse, 16-bit absolute X/Y 0..=32767).
    pub async fn create_pointer_service(&mut self) -> Result<u64, HidError> {
        const POINTER_SERVICE_ID: u64 = 0x1_0000_2002;
        const POINTER_REPORT_DESCRIPTOR: [u8; 51] = [
            0x05, 0x01,       // Usage Page (Generic Desktop)
            0x09, 0x02,       // Usage (Mouse)
            0xA1, 0x01,       // Collection (Application)
            0x09, 0x01,       //   Usage (Pointer)
            0xA1, 0x00,       //   Collection (Physical)
            0x05, 0x09,       //     Usage Page (Button)
            0x19, 0x01,       //     Usage Minimum (1)
            0x29, 0x03,       //     Usage Maximum (3)
            0x15, 0x00,       //     Logical Minimum (0)
            0x25, 0x01,       //     Logical Maximum (1)
            0x95, 0x03,       //     Report Count (3)
            0x75, 0x01,       //     Report Size (1)
            0x81, 0x02,       //     Input (Data, Var, Abs)
            0x95, 0x01,       //     Report Count (1)
            0x75, 0x05,       //     Report Size (5)
            0x81, 0x03,       //     Input (Const, Var, Abs)
            0x05, 0x01,       //     Usage Page (Generic Desktop)
            0x09, 0x30,       //     Usage (X)
            0x09, 0x31,       //     Usage (Y)
            0x15, 0x00,       //     Logical Minimum (0)
            0x26, 0xFF, 0x7F, //     Logical Maximum (32767)
            0x75, 0x10,       //     Report Size (16)
            0x95, 0x02,       //     Report Count (2)
            0x81, 0x02,       //     Input (Data, Var, Abs)
            0xC0,             //   End Collection
            0xC0,             // End Collection
        ];

        let usage = XPCObject::Int64(2);
        let usage_page = XPCObject::Int64(1);
        let vendor_id = XPCObject::Int64(0x05AC);
        let product_id = XPCObject::Int64(0x030D);
        let service_id = XPCObject::UInt64(POINTER_SERVICE_ID);

        let mut usage_pair = Dictionary::new();
        usage_pair.insert("DeviceUsage".into(), usage.clone());
        usage_pair.insert("DeviceUsagePage".into(), usage_page.clone());

        let mut codable_usage_pair = Dictionary::new();
        codable_usage_pair.insert("DeviceUsage".into(), codable_value("int", usage.clone()));
        codable_usage_pair.insert(
            "DeviceUsagePage".into(),
            codable_value("int", usage_page.clone()),
        );

        let mut storage = Dictionary::new();
        storage.insert(
            "Manufacturer".into(),
            codable_value("string", XPCObject::String("Kairos".into())),
        );
        storage.insert(
            "Product".into(),
            codable_value("string", XPCObject::String("Kairos Virtual Pointer".into())),
        );
        storage.insert("ProductID".into(), codable_value("int", product_id.clone()));
        storage.insert("VendorID".into(), codable_value("int", vendor_id.clone()));
        storage.insert("PrimaryUsage".into(), codable_value("int", usage.clone()));
        storage.insert(
            "PrimaryUsagePage".into(),
            codable_value("int", usage_page.clone()),
        );
        storage.insert(
            "DeviceUsagePairs".into(),
            codable_value(
                "array",
                XPCObject::Array(vec![codable_value(
                    "dictionary",
                    XPCObject::Dictionary(codable_usage_pair),
                )]),
            ),
        );
        storage.insert(
            "Transport".into(),
            codable_value("string", XPCObject::String("USB".into())),
        );
        storage.insert(
            "ReportDescriptor".into(),
            codable_value("data", XPCObject::Data(POINTER_REPORT_DESCRIPTOR.to_vec())),
        );
        storage.insert(
            "UniversalControlVirtualService".into(),
            codable_value("bool", XPCObject::Bool(true)),
        );
        storage.insert(
            "_ServiceID".into(),
            codable_value("uint", service_id.clone()),
        );

        let mut properties = Dictionary::new();
        properties.insert(
            "DeviceUsagePairs".into(),
            XPCObject::Array(vec![XPCObject::Dictionary(usage_pair)]),
        );
        properties.insert("PrimaryUsage".into(), XPCObject::UInt64(2));
        properties.insert("PrimaryUsagePage".into(), XPCObject::UInt64(1));
        properties.insert("Product".into(), XPCObject::String("Kairos Virtual Pointer".into()));
        properties.insert("ProductID".into(), product_id);
        properties.insert("VendorID".into(), vendor_id);
        properties.insert(
            "_CoreDevice_codablePropertyStorage".into(),
            XPCObject::Dictionary(storage),
        );
        properties.insert("_ServiceID".into(), service_id);

        let mut create_service = Dictionary::new();
        create_service.insert("_0".into(), XPCObject::Dictionary(properties));

        let mut payload = Dictionary::new();
        payload.insert(
            "createService".into(),
            XPCObject::Dictionary(create_service),
        );
        let request = universal_hid_request(payload);
        self.inner.send_object(request, true).await?;
        let response = self.inner.recv().await?;
        let assigned_id = parse_created_keyboard_service_id(&response)?;
        Ok(assigned_id)
    }

    /// Send a 5-byte absolute pointer report (`buttons=0`, `x=0..=32767`, `y=0..=32767`).
    pub async fn send_pointer_abs(
        &mut self,
        service_id: u64,
        x_u16: u16,
        y_u16: u16,
    ) -> Result<(), HidError> {
        let abs_x = (x_u16 >> 1).to_le_bytes();
        let abs_y = (y_u16 >> 1).to_le_bytes();
        let report = vec![0x00, abs_x[0], abs_x[1], abs_y[0], abs_y[1]];
        self.send_report(service_id, report).await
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

# 5. FFI diagnostic log callback & virtual pointer commands exported to Swift (KairosLogStore)
patch('Rust/DeviceHubFFI/include/device_hub_ffi.h', [
    ('#ifdef __cplusplus\n} // extern "C"\n#endif\n\n#endif // DEVICE_HUB_FFI_H', '''typedef void (*DhDiagnosticCallback)(uint8_t level, const char *message);
void dh_set_diagnostic_callback(DhDiagnosticCallback callback);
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

#[derive(Debug, Clone, Copy)]
pub(crate) enum PointerCommand {
    Move { x: u16, y: u16 },
    Highlight { x: u16, y: u16, w: u16, h: u16 },
}

static POINTER_TX: std::sync::Mutex<Option<tokio::sync::mpsc::UnboundedSender<PointerCommand>>> =
    std::sync::Mutex::new(None);

pub(crate) struct PointerChannelGuard;

impl PointerChannelGuard {
    pub(crate) fn install() -> (Self, tokio::sync::mpsc::UnboundedReceiver<PointerCommand>) {
        let (tx, rx) = tokio::sync::mpsc::unbounded_channel();
        if let Ok(mut guard) = POINTER_TX.lock() {
            *guard = Some(tx);
        }
        (Self, rx)
    }
}

impl Drop for PointerChannelGuard {
    fn drop(&mut self) {
        if let Ok(mut guard) = POINTER_TX.lock() {
            *guard = None;
        }
    }
}

#[unsafe(no_mangle)]
pub extern "C" fn dh_pointer_move(x_u16: u16, y_u16: u16) -> i32 {
    if let Ok(guard) = POINTER_TX.lock() {
        if let Some(ref tx) = *guard {
            if tx.send(PointerCommand::Move { x: x_u16, y: y_u16 }).is_ok() {
                return 0;
            }
        }
    }
    -1
}

#[unsafe(no_mangle)]
pub extern "C" fn dh_pointer_highlight(x_u16: u16, y_u16: u16, w_u16: u16, h_u16: u16) -> i32 {
    if let Ok(guard) = POINTER_TX.lock() {
        if let Some(ref tx) = *guard {
            if tx.send(PointerCommand::Highlight { x: x_u16, y: y_u16, w: w_u16, h: h_u16 }).is_ok() {
                return 0;
            }
        }
    }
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
# - Dynamic ActiveDisplayInfo (uniqueId, integer displayID, primary, currentOrientation, nativeOrientation)
# - Dynamic UniversalHidServiceClient surface selection (_ServiceID) after audio->video + 300ms + reconnect
# - HID_AUTH_IDLE_MS = 4500ms, never tear down while touch_active, explicit error on ensure_active failure
# - Never permanently fall back to DVT black frames on unfolded secondary display (LCD-1)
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

fn command_needs_hid_auth(command: &ControlCommand) -> bool {
    matches!(command, ControlCommand::Touch(_) | ControlCommand::Keyboard(_))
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

fn pick_touch_service_id(
    surfaces: &[idevice::services::core_device::hid::HidSurface],
    active_display: Option<&ActiveDisplayInfo>,
) -> u64 {
    let digitizers: Vec<_> = surfaces
        .iter()
        .filter(|s| s.primary_usage_page == Some(0x0D))
        .collect();
    if digitizers.is_empty() {
        return idevice::services::core_device::hid::DIGITIZER_SURFACE_MAIN_TOUCHSCREEN;
    }
    if digitizers.len() == 1 {
        return digitizers[0].service_id;
    }
    if let Some(active) = active_display {
        if let Some(matched) = digitizers.iter().find(|s| {
            s.product.as_deref().map(|p| p.contains(active.unique_id.as_str())).unwrap_or(false)
        }) {
            return matched.service_id;
        }
        if let Some(name) = active.name.as_deref().filter(|n| !n.is_empty()) {
            if let Some(matched) = digitizers.iter().find(|s| {
                s.product.as_deref().map(|p| p.contains(name)).unwrap_or(false)
            }) {
                return matched.service_id;
            }
        }
    }
    let is_secondary = active_display.map(|d| d.is_secondary()).unwrap_or(false);
    if is_secondary {
        if let Some(non_main) = digitizers.iter().find(|s| {
            s.service_id != idevice::services::core_device::hid::DIGITIZER_SURFACE_MAIN_TOUCHSCREEN
                && s.service_id != idevice::services::core_device::hid::DIGITIZER_SURFACE_TOUCHSCREEN_GESTURE
        }) {
            return non_main.service_id;
        }
        if let Some(non_main) = digitizers.iter().find(|s| {
            s.service_id != idevice::services::core_device::hid::DIGITIZER_SURFACE_MAIN_TOUCHSCREEN
        }) {
            return non_main.service_id;
        }
    }
    if let Some(main) = digitizers.iter().find(|s| {
        s.service_id == idevice::services::core_device::hid::DIGITIZER_SURFACE_MAIN_TOUCHSCREEN
    }) {
        return main.service_id;
    }
    digitizers[0].service_id
}

async fn refresh_touch_surface(
    universal_hid: &mut UniversalHidServiceClient<Box<dyn idevice::ReadWrite>>,
    active_display: Option<&ActiveDisplayInfo>,
) -> u64 {
    match tokio::time::timeout(Duration::from_secs(3), universal_hid.list_connected_services()).await {
        Ok(Ok(surfaces)) => {
            let chosen = pick_touch_service_id(&surfaces, active_display);
            let desc: Vec<String> = surfaces
                .iter()
                .map(|s| {
                    format!(
                        "{{id={},prod={:?},page={:?},usage={:?}}}",
                        s.service_id, s.product, s.primary_usage_page, s.primary_usage
                    )
                })
                .collect();
            crate::emit_diagnostic(
                1,
                &format!(
                    "hid_surfaces count={} chosen_touch_service_id={} active_uid={:?} active_id={:?} surfaces=[{}]",
                    surfaces.len(),
                    chosen,
                    active_display.map(|d| d.unique_id.as_str()),
                    active_display.and_then(|d| d.display_id),
                    desc.join(",")
                ),
            );
            chosen
        }
        Ok(Err(err)) => {
            crate::emit_diagnostic(
                2,
                &format!("hid_surfaces list_connected_services error={err:?}, fallback=257"),
            );
            idevice::services::core_device::hid::DIGITIZER_SURFACE_MAIN_TOUCHSCREEN
        }
        Err(_) => {
            crate::emit_diagnostic(2, "hid_surfaces list_connected_services timeout, fallback=257");
            idevice::services::core_device::hid::DIGITIZER_SURFACE_MAIN_TOUCHSCREEN
        }
    }
}

/// Manages an on-demand CoreDevice `displayservice` media stream during PNG probe mode.
/// Strict upstream `audio -> video` order with the real integer `displayID` from `getdisplayinfo`,
/// followed by 300ms settle + `UniversalHidServiceClient` reconnect so `backboardd` binds the
/// authenticated HID surface. Idle teardown after 4500ms frees WebRTC microphone capture.
const HID_AUTH_IDLE_MS: u64 = 4500;
const HID_AUTH_START_TIMEOUT: Duration = Duration::from_secs(4);

struct HidAuthSession {
    client: Option<DisplayServiceClient<Box<dyn idevice::ReadWrite>>>,
    audio_udp: tcp::handle::UdpSocketHandle,
    video_udp: tcp::handle::UdpSocketHandle,
    receiver_ip: String,
    sender_ip: String,
    active: bool,
    active_display_id: Option<i64>,
    idle_deadline: Option<tokio::time::Instant>,
}

impl HidAuthSession {
    async fn prepare(
        adapter: &mut tcp::handle::AdapterHandle,
        handshake: &mut RsdHandshake,
    ) -> Option<Self> {
        if !handshake.services.contains_key(DISPLAY_SERVICE) {
            return None;
        }
        let audio_udp = adapter.bind_udp(0).await.ok()?;
        let video_udp = adapter.bind_udp(0).await.ok()?;
        let receiver_ip = adapter.host_ip().to_string();
        let sender_ip = adapter.peer_ip().to_string();
        Some(Self {
            client: None,
            audio_udp,
            video_udp,
            receiver_ip,
            sender_ip,
            active: false,
            active_display_id: None,
            idle_deadline: None,
        })
    }

    fn touch_idle_deadline(&mut self) {
        self.idle_deadline = Some(tokio::time::Instant::now() + Duration::from_millis(HID_AUTH_IDLE_MS));
    }

    fn extend_idle_deadline_for_active_touch(&mut self) {
        self.idle_deadline = Some(tokio::time::Instant::now() + Duration::from_millis(500));
    }

    async fn reconnect_client(
        &mut self,
        adapter: &mut tcp::handle::AdapterHandle,
        handshake: &mut RsdHandshake,
    ) -> Result<(), PublicFailure> {
        if self.client.is_some() {
            return Ok(());
        }
        if !handshake.services.contains_key(DISPLAY_SERVICE) {
            return Err(display_service_connection_failed());
        }
        let client = stage(
            HID_AUTH_START_TIMEOUT,
            display_service_connection_failed(),
            DisplayServiceClient::connect_rsd(adapter, handshake),
        )
        .await?;
        self.client = Some(client);
        Ok(())
    }

    /// Ensures the `displayservice` media stream is active for the currently active display.
    /// Returns `Ok(true)` when a new stream was just established (caller MUST reconnect
    /// `UniversalHidServiceClient` and re-enumerate HID surfaces), `Ok(false)` if already active
    /// on the matching display, or `Err(PublicFailure)` on failure (never silently ignored).
    async fn ensure_active(
        &mut self,
        active_display: Option<&ActiveDisplayInfo>,
    ) -> Result<bool, PublicFailure> {
        self.touch_idle_deadline();
        let desired_display_id = active_display
            .and_then(|d| d.display_id)
            .unwrap_or(PRIMARY_DISPLAY_ID);

        if self.active && self.active_display_id == Some(desired_display_id) {
            return Ok(false);
        }
        if self.active && self.active_display_id != Some(desired_display_id) {
            crate::emit_diagnostic(
                1,
                &format!(
                    "hid_auth_stream switching display_id {:?} -> {}",
                    self.active_display_id, desired_display_id
                ),
            );
            if let Some(display) = self.client.as_mut() {
                let _ = tokio::time::timeout(Duration::from_secs(2), display.stop_media_stream()).await;
            }
            self.active = false;
            self.active_display_id = None;
        }

        let Some(display) = self.client.as_mut() else {
            self.idle_deadline = None;
            crate::emit_diagnostic(3, "hid_auth_stream=failed reason=no_display_client");
            return Err(display_service_connection_failed());
        };

        let started = std::time::Instant::now();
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

        // Build candidate display IDs strictly from getdisplayinfo's real integer displayID first.
        let mut candidate_ids: Vec<i64> = Vec::with_capacity(2);
        if let Some(real_id) = active_display.and_then(|d| d.display_id) {
            candidate_ids.push(real_id);
        }
        if !candidate_ids.contains(&PRIMARY_DISPLAY_ID) {
            candidate_ids.push(PRIMARY_DISPLAY_ID);
        }

        // Pass 1: Video-only first (zero audio session impact, avoids CoreDeviceError 9022
        // "A phone or VoIP call is currently in progress on the device." during WebRTC voice).
        let mut last_video_only_err = String::from("no_candidate");
        let mut voip_call_blocked = false;
        for &display_id in &candidate_ids {
            let video_call_id = uuid::Uuid::new_v4().to_string().to_uppercase();
            let our_video_ssrc = nonzero_video_ssrc(uuid::Uuid::new_v4());
            let Ok(video_offer) =
                build_userspace_video_offer(&video_call_id, &call_info, our_video_ssrc)
            else {
                last_video_only_err = "video_offer_build".into();
                continue;
            };
            let video_parameters = build_start_video_parameters(
                &self.receiver_ip,
                self.video_udp.local_port(),
                &self.sender_ip,
                VIDEO_SENDER_PORT,
                video_offer,
                CLIENT_SUPPORTED_FEATURES,
                display_id,
                client_session_id,
            );
            match tokio::time::timeout(HID_AUTH_START_TIMEOUT, display.start_media_stream(video_parameters)).await {
                Ok(Ok(_)) => {
                    self.active = true;
                    self.active_display_id = Some(display_id);
                    crate::emit_diagnostic(
                        1,
                        &format!(
                            "hid_auth_stream=ok mode=video_only display_id={} active_uid={:?} elapsed_ms={}",
                            display_id,
                            active_display.map(|d| d.unique_id.as_str()),
                            started.elapsed().as_millis()
                        ),
                    );
                    // Wait 300ms for backboardd to re-match authenticated HID surfaces.
                    tokio::time::sleep(Duration::from_millis(300)).await;
                    return Ok(true);
                }
                Ok(Err(err)) => {
                    let err_str = format!("{err:?}");
                    last_video_only_err = format!("display_id={display_id} err={err_str}");
                    if err_str.contains("9022") || err_str.contains("VoIP call") {
                        voip_call_blocked = true;
                        break;
                    }
                }
                Err(_) => {
                    last_video_only_err = format!("display_id={display_id} timeout");
                }
            }
        }

        if voip_call_blocked {
            crate::emit_diagnostic(
                2,
                &format!(
                    "hid_auth_stream=deferred reason=voip_call_9022 detail={} elapsed_ms={}",
                    last_video_only_err,
                    started.elapsed().as_millis()
                ),
            );
            self.client = None;
            self.active = false;
            self.active_display_id = None;
            self.idle_deadline = None;
            return Err(media_start_failure());
        }

        // Pass 2: Fallback audio -> video with a fresh client_session_id if iOS requires audio setup first.
        let av_session_id = uuid::Uuid::new_v4();
        let audio_call_id = uuid::Uuid::new_v4().to_string().to_uppercase();
        let audio_offer = build_screen_audio_offer(&audio_call_id, &call_info).map_err(|_| {
            crate::emit_diagnostic(3, "hid_auth_stream=failed reason=audio_offer_build");
            media_start_failure()
        })?;
        let audio_parameters = build_start_audio_parameters(
            &self.receiver_ip,
            self.audio_udp.local_port(),
            &self.sender_ip,
            AUDIO_SENDER_PORT,
            audio_offer,
            CLIENT_SUPPORTED_FEATURES,
            av_session_id,
        );
        match tokio::time::timeout(HID_AUTH_START_TIMEOUT, display.start_media_stream(audio_parameters)).await {
            Ok(Ok(_)) => {}
            Ok(Err(err)) => {
                crate::emit_diagnostic(
                    3,
                    &format!(
                        "hid_auth_stream=failed stage=audio video_only=({}) err={err:?} elapsed_ms={}",
                        last_video_only_err,
                        started.elapsed().as_millis()
                    ),
                );
                self.client = None;
                self.active = false;
                self.active_display_id = None;
                self.idle_deadline = None;
                return Err(media_start_failure());
            }
            Err(_) => {
                crate::emit_diagnostic(
                    3,
                    &format!(
                        "hid_auth_stream=failed stage=audio video_only=({}) reason=timeout elapsed_ms={}",
                        last_video_only_err,
                        started.elapsed().as_millis()
                    ),
                );
                self.client = None;
                self.active = false;
                self.active_display_id = None;
                self.idle_deadline = None;
                return Err(media_start_failure());
            }
        }

        let mut last_video_err = String::from("no_candidate");
        for &display_id in &candidate_ids {
            let video_call_id = uuid::Uuid::new_v4().to_string().to_uppercase();
            let our_video_ssrc = nonzero_video_ssrc(uuid::Uuid::new_v4());
            let Ok(video_offer) =
                build_userspace_video_offer(&video_call_id, &call_info, our_video_ssrc)
            else {
                last_video_err = "video_offer_build".into();
                continue;
            };
            let video_parameters = build_start_video_parameters(
                &self.receiver_ip,
                self.video_udp.local_port(),
                &self.sender_ip,
                VIDEO_SENDER_PORT,
                video_offer,
                CLIENT_SUPPORTED_FEATURES,
                display_id,
                av_session_id,
            );
            match tokio::time::timeout(HID_AUTH_START_TIMEOUT, display.start_media_stream(video_parameters)).await {
                Ok(Ok(_)) => {
                    self.active = true;
                    self.active_display_id = Some(display_id);
                    crate::emit_diagnostic(
                        1,
                        &format!(
                            "hid_auth_stream=ok mode=audio_video display_id={} active_uid={:?} elapsed_ms={}",
                            display_id,
                            active_display.map(|d| d.unique_id.as_str()),
                            started.elapsed().as_millis()
                        ),
                    );
                    // Wait 300ms for backboardd to re-match authenticated HID surfaces.
                    tokio::time::sleep(Duration::from_millis(300)).await;
                    return Ok(true);
                }
                Ok(Err(err)) => {
                    last_video_err = format!("display_id={display_id} err={err:?}");
                }
                Err(_) => {
                    last_video_err = format!("display_id={display_id} timeout");
                }
            }
        }

        let _ = tokio::time::timeout(Duration::from_secs(2), display.stop_media_stream()).await;
        crate::emit_diagnostic(
            3,
            &format!(
                "hid_auth_stream=failed stage=video video_only=({}) detail={} elapsed_ms={}",
                last_video_only_err,
                last_video_err,
                started.elapsed().as_millis()
            ),
        );
        self.client = None;
        self.active = false;
        self.active_display_id = None;
        self.idle_deadline = None;
        Err(video_negotiation_rejected())
    }

    async fn stop_if_active(&mut self) {
        self.idle_deadline = None;
        if self.active {
            if let Some(display) = self.client.as_mut() {
                let _ = tokio::time::timeout(Duration::from_secs(2), display.stop_media_stream()).await;
            }
            crate::emit_diagnostic(
                1,
                &format!(
                    "hid_auth_stream=stopped display_id={:?} idle_ms={}",
                    self.active_display_id, HID_AUTH_IDLE_MS
                ),
            );
            self.active = false;
            self.active_display_id = None;
        }
        self.client = None;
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
    ("    let mut universal_hid = stage(INPUT_TIMEOUT, input_service_connection_failed(),",
     """    let mut hid_auth = HidAuthSession::prepare(adapter, handshake).await;
    let mut universal_hid = stage(INPUT_TIMEOUT, input_service_connection_failed(),"""),
    ("    let initial_orientation = stage(INPUT_TIMEOUT, orientation_state_failed(),\n        orientation.current_orientation()).await?;",
     "    let mut current_orientation = stage(INPUT_TIMEOUT, orientation_state_failed(),\n        orientation.current_orientation()).await?;"),
    ("    let keyboard_service_id = stage(INPUT_TIMEOUT, input_service_connection_failed(),",
     "    let mut keyboard_service_id = stage(INPUT_TIMEOUT, input_service_connection_failed(),"),
    ("    let result = 'probe: loop {", """    let mut screen = open_screenshot_service(readiness, adapter, handshake).await.ok();
    let mut active_display = query_active_display_info(adapter, handshake).await;
    let mut touch_service_id = refresh_touch_surface(&mut universal_hid, active_display.as_ref()).await;
    let mut last_touch_display_uid = active_display.as_ref().map(|d| d.unique_id.clone());
    let mut frame_counter: u32 = 0;
    let mut consecutive_capture_failures: u32 = 0;
    let mut pending_hid_command: Option<ControlCommand> = None;
    let (_pointer_guard, mut pointer_rx) = crate::PointerChannelGuard::install();
    let mut pointer_service_id: Option<u64> = None;
    let mut pointer_unavailable: bool = false;
    let result = 'probe: loop {
        if active_display.as_ref().map(|d| d.unique_id.as_str()) != last_touch_display_uid.as_deref() {
            touch_service_id = refresh_touch_surface(&mut universal_hid, active_display.as_ref()).await;
            last_touch_display_uid = active_display.as_ref().map(|d| d.unique_id.clone());
        }
        if let Some(command) = pending_hid_command.take() {
            if command_needs_hid_auth(&command) {
                if let Some(ref mut auth) = hid_auth {
                    match auth.reconnect_client(adapter, handshake).await {
                        Ok(()) => match auth.ensure_active(active_display.as_ref()).await {
                            Ok(true) => {
                                // Stream newly established & settled 300ms: reconnect UniversalHidServiceClient
                                // so dtuhidd/backboardd binds the authenticated HID surface, then enumerate surfaces.
                                match stage(
                                    INPUT_TIMEOUT,
                                    input_service_connection_failed(),
                                    UniversalHidServiceClient::connect_rsd(adapter, handshake),
                                ).await {
                                    Ok(mut client) => {
                                        match stage(
                                            INPUT_TIMEOUT,
                                            input_service_connection_failed(),
                                            client.create_keyboard_service(&KeyboardServiceConfiguration::default()),
                                        ).await {
                                            Ok(id) => {
                                                universal_hid = client;
                                                keyboard_service_id = id;
                                                pointer_service_id = None;
                                                touch_service_id = refresh_touch_surface(&mut universal_hid, active_display.as_ref()).await;
                                                last_touch_display_uid = active_display.as_ref().map(|d| d.unique_id.clone());
                                            }
                                            Err(failure) => {
                                                crate::emit_diagnostic(
                                                    3,
                                                    &format!(
                                                        "hid_auth_stream=keyboard_recreate_failed code={} stage={} keeping_existing_hid=true",
                                                        failure.code, failure.stage
                                                    ),
                                                );
                                            }
                                        }
                                    }
                                    Err(failure) => {
                                        crate::emit_diagnostic(
                                            3,
                                            &format!(
                                                "hid_auth_stream=hid_reconnect_failed code={} stage={} keeping_existing_hid=true",
                                                failure.code, failure.stage
                                            ),
                                        );
                                    }
                                }
                            }
                            Ok(false) => {}
                            Err(failure) => {
                                // NEVER kill the DeviceHub session on a single HidAuthSession failure.
                                crate::emit_diagnostic(
                                    2,
                                    &format!(
                                        "hid_auth_stream=nonfatal_fallback code={} stage={} proceeding_without_display_auth=true",
                                        failure.code, failure.stage
                                    ),
                                );
                            }
                        },
                        Err(failure) => {
                            crate::emit_diagnostic(
                                2,
                                &format!(
                                    "hid_auth_stream=reconnect_failed code={} stage={} proceeding_without_display_auth=true",
                                    failure.code, failure.stage
                                ),
                            );
                        }
                    }
                }
            }
            if let Err(failure) = handle_control_command(command, None, 0,
                &mut universal_hid, touch_service_id, keyboard_service_id, &mut indigo_hid,
                &mut orientation, &mut cleanup).await {
                crate::emit_diagnostic(
                    3,
                    &format!(
                        "hid_command_failed code={} stage={} msg={} session_kept_alive=true",
                        failure.code, failure.stage, failure.message
                    ),
                );
            }
        }
        if frame_counter > 0 && frame_counter % 25 == 0 {
            if let Ok(refreshed_ori) = orientation.current_orientation().await {
                current_orientation = refreshed_ori;
            }
        }
        let current_display_id = active_display
            .as_ref()
            .and_then(|d| d.display_id)
            .unwrap_or(PRIMARY_DISPLAY_ID);"""),
    ("        loop {\n            tokio::select! {",
     """        loop {
            let auth_deadline = hid_auth.as_ref().and_then(|a| if a.active { a.idle_deadline } else { None });
            tokio::select! {"""),
    ("                    if let Err(failure) = handle_control_command(command, None, 0,\n                        &mut universal_hid, keyboard_service_id, &mut indigo_hid,\n                        &mut orientation, &mut cleanup).await {\n                        break 'probe Err(failure);\n                    }",
     """                    if command_needs_hid_auth(&command) {
                        if let Some(ref mut auth) = hid_auth {
                            if !auth.active
                                || auth.client.is_none()
                                || auth.active_display_id != Some(current_display_id)
                            {
                                pending_hid_command = Some(command);
                                break;
                            }
                            auth.touch_idle_deadline();
                        }
                    }
                    if let Err(failure) = handle_control_command(command, None, 0,
                        &mut universal_hid, touch_service_id, keyboard_service_id, &mut indigo_hid,
                        &mut orientation, &mut cleanup).await {
                        crate::emit_diagnostic(
                            3,
                            &format!(
                                "hid_command_failed code={} stage={} msg={} session_kept_alive=true",
                                failure.code, failure.stage, failure.message
                            ),
                        );
                    }"""),
    ("                outcome = &mut capture => {",
     """                _ = async {
                    match auth_deadline {
                        Some(deadline) => tokio::time::sleep_until(deadline).await,
                        None => std::future::pending::<()>().await,
                    }
                }, if auth_deadline.is_some() => {
                    if cleanup.touch_active {
                        if let Some(ref mut auth) = hid_auth {
                            auth.extend_idle_deadline_for_active_touch();
                        }
                    } else if let Some(ref mut auth) = hid_auth {
                        auth.stop_if_active().await;
                    }
                }
                Some(ptr_cmd) = pointer_rx.recv() => {
                    if !pointer_unavailable {
                        if pointer_service_id.is_none() {
                            match tokio::time::timeout(
                                Duration::from_secs(3),
                                universal_hid.create_pointer_service(),
                            ).await {
                                Ok(Ok(id)) => {
                                    pointer_service_id = Some(id);
                                    crate::emit_diagnostic(
                                        1,
                                        &format!("hid_pointer=registered service_id={id}"),
                                    );
                                }
                                Ok(Err(err)) => {
                                    pointer_unavailable = true;
                                    crate::emit_diagnostic(
                                        2,
                                        &format!("hid_pointer=unavailable reason={err:?} fallback=pip_red_box"),
                                    );
                                }
                                Err(_) => {
                                    pointer_unavailable = true;
                                    crate::emit_diagnostic(
                                        2,
                                        "hid_pointer=unavailable reason=timeout fallback=pip_red_box",
                                    );
                                }
                            }
                        }
                        if let Some(pid) = pointer_service_id {
                            match ptr_cmd {
                                crate::PointerCommand::Move { x, y } => {
                                    if let Err(err) = universal_hid.send_pointer_abs(pid, x, y).await {
                                        pointer_unavailable = true;
                                        crate::emit_diagnostic(
                                            2,
                                            &format!("hid_pointer=send_failed err={err:?} fallback=pip_red_box"),
                                        );
                                    }
                                }
                                crate::PointerCommand::Highlight { x, y, w, h } => {
                                    let cx = x.saturating_add(w / 2);
                                    let cy = y.saturating_add(h / 2);
                                    let waypoints: [(u16, u16); 5] = if w > 256 && h > 256 {
                                        let x2 = x.saturating_add(w);
                                        let y2 = y.saturating_add(h);
                                        [(x, y), (x2, y), (x2, y2), (x, y2), (cx, cy)]
                                    } else {
                                        let r: u16 = 1200;
                                        [
                                            (cx.saturating_sub(r), cy),
                                            (cx, cy.saturating_sub(r)),
                                            (cx.saturating_add(r), cy),
                                            (cx, cy.saturating_add(r)),
                                            (cx, cy),
                                        ]
                                    };
                                    for (idx, (wx, wy)) in waypoints.iter().enumerate() {
                                        if let Err(err) = universal_hid.send_pointer_abs(pid, *wx, *wy).await {
                                            pointer_unavailable = true;
                                            crate::emit_diagnostic(
                                                2,
                                                &format!("hid_pointer=highlight_failed err={err:?} fallback=pip_red_box"),
                                            );
                                            break;
                                        }
                                        if idx + 1 < waypoints.len() {
                                            tokio::time::sleep(Duration::from_millis(26)).await;
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
                outcome = &mut capture => {"""),
    ("    cleanup_inputs(&mut cleanup, &mut universal_hid, keyboard_service_id, &mut indigo_hid).await;\n    result",
     """    cleanup_inputs(&mut cleanup, &mut universal_hid, keyboard_service_id, &mut indigo_hid).await;
    if let Some(ref mut auth) = hid_auth {
        auth.stop_if_active().await;
    }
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
                        // Refresh active display and immediately reconnect CoreDevice screencaptureservice.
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
                                // NEVER fall back to DVT on secondary/unfolded display (LCD-1), because DVT
                                // only captures the powered-off outer LCD-0 (37KB black frame) forever.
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
                                    // Primary display: allow transient single-frame DVT fallback without
                                    // permanently disabling CoreDevice reconnect on subsequent frames.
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
            // STRICT ORDER: publish DisplayGeometry BEFORE Screenshot so Swift always validates
            // touch coordinates against the matching native portrait geometry & real orientation.
            emitter.display_geometry(geometry)?;
            emitter.screenshot(screenshot_bytes, dimensions)?;'''),
    ('                if let Err(failure) = handle_control_command(\n                        command,\n                        Some(&video_udp),\n                        VIDEO_SENDER_PORT,\n                        &mut universal_hid,\n                        keyboard_service_id,',
     '                if let Err(failure) = handle_control_command(\n                        command,\n                        Some(&video_udp),\n                        VIDEO_SENDER_PORT,\n                        &mut universal_hid,\n                        idevice::services::core_device::hid::DIGITIZER_SURFACE_MAIN_TOUCHSCREEN,\n                        keyboard_service_id,'),
    ('async fn handle_control_command(\n    command: ControlCommand,\n    video_udp: Option<&tcp::handle::UdpSocketHandle>,\n    remote_video_port: u16,\n    universal_hid: &mut UniversalHidServiceClient<Box<dyn idevice::ReadWrite>>,\n    keyboard_service_id: u64,',
     'async fn handle_control_command(\n    command: ControlCommand,\n    video_udp: Option<&tcp::handle::UdpSocketHandle>,\n    remote_video_port: u16,\n    universal_hid: &mut UniversalHidServiceClient<Box<dyn idevice::ReadWrite>>,\n    touch_service_id: u64,\n    keyboard_service_id: u64,'),
    ('                    universal_hid\n                        .tap(x, y)',
     '                    universal_hid\n                        .tap_on(touch_service_id, x, y)'),
    ('                    universal_hid\n                        .send_touch(TouchEvent::Down(TouchPoint::new(x, y)), None)',
     '                    universal_hid\n                        .send_touch_on(touch_service_id, TouchEvent::Down(TouchPoint::new(x, y)), None)'),
    ('                    universal_hid\n                        .send_touch(TouchEvent::Move(TouchPoint::new(x, y)), None)',
     '                    universal_hid\n                        .send_touch_on(touch_service_id, TouchEvent::Move(TouchPoint::new(x, y)), None)'),
    ('                    universal_hid\n                        .send_touch(TouchEvent::Up(TouchPoint::new(x, y)), None)',
     '                    universal_hid\n                        .send_touch_on(touch_service_id, TouchEvent::Up(TouchPoint::new(x, y)), None)'),
    ('                    universal_hid\n                        .send_touch(TouchEvent::Cancel, None)',
     '                    universal_hid\n                        .send_touch_on(touch_service_id, TouchEvent::Cancel, None)'),
    ('    emitter.listener_ready(port)?;', '''    emitter.listener_ready(port)?;
    let code = PairableHost::<RpPairingSocket<TcpStream>>::new_code();
    emitter.pairing_code(code.to_string())?;'''),
    ('let mut host = PairableHost::new(socket, host_info);',
     'let mut host = PairableHost::new(socket, host_info).with_code(code);'),
])

# The dependency in this build directory is the verified snapshot with the change above.
p = Path('Scripts/build-protocol-xcframework.sh')
s = p.read_text().replace('python3 "$REPOSITORY_ROOT/BuildSupport/bootstrap_idevice.py"', '')
p.write_text(s)
PY
bash Scripts/build-protocol-xcframework.sh
rsync -a Rust/Artifacts/DeviceHubFFI.xcframework/ ../devicehub/Rust/Artifacts/DeviceHubFFI.xcframework/
