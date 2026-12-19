# Changelog

All notable changes to this project are documented here. The format follows
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and versions follow
[Semantic Versioning](https://semver.org/).

## [0.2.5] - 2026-12-20

### Added
- **ESP32-S3 Native USB-HID + BLE Hardware Bridge Firmware (`Firmware/KairosHIDBridge/` + `Scripts/flash-esp32-s3.sh`)**:
  - Added PlatformIO firmware targeting both `seeed_xiao_esp32s3` (recommended, GPIO21 LED) and `esp32s3_supermini` with native USB-OTG HID enabled (`ARDUINO_USB_MODE=0`, `ARDUINO_USB_CDC_ON_BOOT=0`) exposing composite `USBHIDMouse` + `USBHIDKeyboard` to iPhone.
  - Implemented BLE GATT server (`Kairos-HID`, Service `8A4F0001-...`, Command `8A4F0002-...`, Status Notify `8A4F0003-...`) with decoupled command queue, LED status heartbeat, and automatic re-advertising on disconnect.
  - Implemented full hardware instruction set (`ping`, `home` (`Cmd+H`), `tap`, `doubleTap`, `longPress`, `drag`, `scroll`, `typeAscii`, `paste` (`Cmd+V`), `key(name,mods)`, `rehome`, `setCalibration`) and iOS AssistiveTouch relative-coordinate anti-drift linear-zone stepping (`maxStep=12`, `stepDelayMs=15`) with automatic `(0,0)` corner homing on connect, screen geometry changes, or move-count/idle thresholds.
  - Added one-click flash script `Scripts/flash-esp32-s3.sh` (auto serial port detection, `--board xiao|supermini`, `--build-only`) and `Firmware/KairosHIDBridge/README.md` with parts list, flashing instructions, and 3-step iPhone AssistiveTouch setup.
- **Kairos iOS `BLEHIDBridgeDriver` & Control Engine Switcher (`KairosDriver` + `KairosApp`)**:
  - Added `BLEHIDProtocol.swift` (1:1 UUIDs, JSON line codec, MTU chunking, iPhone Duo folded outer / unfolded inner dual-screen calibration profiles, linear-zone step planner, ASCII vs Chinese/Unicode text routing) and `BLEHIDBridgeDriver.swift` (`CoreBluetooth` `CBCentralManager` scan/connect/background-restore/auto-reconnect implementing `PhoneControlDriver`).
  - Added `NSBluetoothAlwaysUsageDescription` and `bluetooth-central` in `UIBackgroundModes` (`project.yml`) so BLE control stays connected while Kairos operates other apps in the background.
  - Added「控制引擎切换：XCTest Runner（纯软件）/ ESP32-S3 硬件桥（零黑屏）」in `KairosDrawerSheet` and `KairosAppCoordinator` (defaulting to `XCTest Runner` for zero regression), with live `Kairos-HID` connection status, manual scan/reconnect, `(0,0)` rehome, outer/inner screen sensitivity sliders, and one-tap「一键测回桌面」(`Cmd+H`) verification.
  - Added unit tests in `BLEHIDBridgeTests.swift` covering wire codec roundtrips, dual-screen Duo calibration, linear-zone anti-drift stepping, ASCII/Unicode routing, and `BLEHIDBridgeDriver` end-to-end flows.

## [0.2.4] - 2026-12-20

### Fixed
- **Fixed iOS 27.4 Chinese / Unicode / Emoji text input end-to-end (`ChatGPTAccount` + `KairosRunner` + `KairosDriver`)**:
  - `v0.2.3` real-device `kairos-diagnostics.jsonl` logs revealed the primary blocker: `ChatGPTAccount.swift` still carried the legacy `v0.1.10` USB-HID system prompt (`"iOS HID keyboard accepts ASCII only — type ASCII pinyin"`), causing ChatGPT Skydive to send `"nihua wocai"` / `"nihuawocai"` instead of `"你画我猜"` and annotate `不能直接输入汉字；拼音搜索已找到相关游戏`.
  - Real-device 5-channel benchmarks on physical iPhone Duo (iOS 27.4) further proved that background `UIPasteboard.general` writes are blocked by iOS `pasteboardd` (`PBErrorDomain` 10/11), whereas `XCPointerEventPath.typeText:` (`synthesizeText`) and `_XCT_sendString:` (`daemonProxy`) natively inject full UTF-8 Chinese, full-width punctuation, Emoji, and mixed ASCII (`你画我猜，你好！🎉 Hello123`) in ~370ms with zero paste permission alerts and zero clipboard side effects.
  - Updated `ChatGPTAccount.swift` system prompt so Skydive sends exact Chinese/Unicode text directly via `computer.text` (and in Spotlight Search).
  - Hardened `KairosRunnerHTTPServer` + `KairosXCTestBridge` (`synthesizeKey:modifierFlags:` / `synthesizePaste` + `changeCount` fail-closed pasteboard guard) with dynamic length-scaled timeouts (`XCTestTextInputPlanner`, up to 30s) so long Chinese paragraphs never time out and never silently fake success on background pasteboard errors.
- **Eliminated unnecessary "Automation Running" overlay triggers, false-positive Runner relaunches, and slow `/health` screenshots (`DeviceHubPhoneConnection` + `KairosAppCoordinator` + `KairosRunner`)**:
  - Removed eager `KairosRunner` launch at app open (`DeviceHub.ready`): Runner now stays cleanly idle while browsing Kairos, pre-warms only when `startSession()` begins (or on-demand for one-tap Home tests), and cleanly shuts down (`POST /shutdown` + `dh_stop_xctest_runner`) on `pauseSession()`, `stopSession()`, disconnect, and `applicationWillTerminate` so iOS immediately exits Automation Mode when Kairos is not actively operating the phone.
  - Replaced per-action / `/health` `XCUIScreen.main.screenshot()` calls with `KairosXCTestBridge.boundsSizeForScreen:` (`[XCUIScreen bounds] / [XCUIScreen scale]`, verified `951×669` vs `950.67×668.67` on unfolded Duo) plus a 30s `(displayID, interfaceOrientation)` geometry cache, dropping `/health` latency from ~250–800ms to ~3–19ms.
  - Added `XCTestRunnerHealthPolicy` (5s freshness window + 1.5s probe timeout with 2 attempts before relaunch) to prevent transient stalls from triggering `KillExisting` Runner restarts and repeated system Automation overlays.

## [0.2.3] - 2026-12-19

### Fixed
- **Fixed iOS 27.4 physical iPhone Duo「返回桌面」no-op (`XCUIDevice.shared.press(.home)` ignored on device)**:
  - Real-device `kairos-diagnostics.jsonl` + XCTest probe screenshots on physical iPhone Duo (iOS 27.4) proved `XCUIDevice.shared.press(.home)` (and `XCDeviceEvent` page `0x0C` / usage `0x40`) stalls ~5.5s and silently does nothing on iOS 27.4, whereas `XCUIApplication(bundleIdentifier: "com.apple.springboard").activate()` reliably returns to the Home Screen in ~0.3–1.4s.
  - Replaced `POST /home` in `KairosRunnerHTTPServer` with `XCUIApplication(bundleIdentifier: "com.apple.springboard").activate()` executing directly on the `XCTestCase` main-thread RunLoop (`DispatchQueue.main.async`), returning structured receipt metadata (`method`, `elapsedMs`, `displayID`, `springboardState`).
- **Fixed iPhone Duo unfolded dual-screen (`LCD-1`) touch coordinate mismatch & Swift 6 `@noescape` text-input crash**:
  - Real-device probe revealed `springboard.frame` erroneously reports the turned-off folded outer screen (`466×678`, `displayID=1`) while unfolded `LCD-1` is active (`950.67×668.67`, `displayID=2`), causing `XCUICoordinate` taps to hit the wrong display and stall ~4.9s.
  - Added Objective-C `KairosXCTestBridge` (`KairosRunner/KairosXCTestBridge.{h,m}`) using `XCUIScreen.main`'s true active `displayID`, screenshot point size, and `XCTRunnerDaemonSession.getInterfaceOrientationWithReply:` to synthesize `tap` / `doubleTap` / `longPress` / `drag` / native Unicode & Chinese `typeText` directly via `XCSynthesizedEventRecord(name:displayID:interfaceOrientation:)` + `XCPointerEventPath`, also eliminating the Swift 6 `@convention(block)` `@noescape` runtime crash in the old `sendStringViaDaemonProxy`.
- **Hardened against zombie Runner processes & stale port 8789 bindings**:
  - `KairosRunnerHTTPServer` refuses to bind port `8789` outside an active `XCTestCase` session and returns `xctestActive` + `daemonActive` + `pid` + `displayID` from `GET /health` (returning HTTP 503 if inactive); `XCTestRunnerClient.health()` rejects responses without `xctestActive: true`.
  - `Scripts/devicehub/build-pairing.sh` now sets `"KillExisting": true` in `dvt/xctest` `run_over_rsd` launch options so any stale/manually-launched `KairosRunner-Runner` process is cleanly terminated before launching a fresh `testmanagerd`-authorized session.

### Added
- **Drawer「一键测回桌面」Quick-Verify Button**:
  - Added a one-tap「一键测回桌面」button inside the Drawer's「这台 iPhone」card when connected, invoking `pressHomeWithResult()` and displaying the live execution method, elapsed ms, display ID, or exact error directly beside the button.

## [0.2.2] - 2026-12-19

### Fixed
- **Fixed iOS 27.4 `KairosRunner` 30-second launch timeout (`appservice listapps` indefinite hang)**:
  - Live `kairos-diagnostics.jsonl` + console traces on physical iPhone Duo (iOS 27.4) proved `com.apple.coredevice.appservice` `listapps` over RemoteXPC stalls indefinitely without returning or erroring (blocking before `dvt/xctest` launch ever began), whereas DVT `ApplicationListingClient` (`com.apple.instruments.server.services.device.applictionListing` over `dtservicehub` with full DTX capability handshake) resolves `KairosRunner-Runner`'s `BundlePath` + `Container` reliably and launches `KairosRunner` through `testmanagerd` to `127.0.0.1:8789/health` readiness in seconds.
  - Promoted DVT `ApplicationListingClient` (using proper `perform_handshake` over `dtservicehub`) to the primary app resolver in `Scripts/devicehub/build-pairing.sh`, added bounded timeouts across every app-lookup and `run_over_rsd` DTX step (`dvt_listing_connect`, `dvt_listing_query`, `dvt_connect`, `testmanagerd_ctrl_connect`, `testmanagerd_main_connect`, `open_*_proxy`, `init_*_session`, `launch_runner`, `authorize_test`, `waiting_driver_channel`, `start_test_plan`, `test_plan_started`), and kept `AppServiceClient::list_developer_apps` (`requireContainerAccess: true`, `includeContainerPaths: true`, 5s timeout) as secondary fallback.
- **Zero-Blindspot Stage Surfacing in Swift UI**:
  - `DeviceHubFFIDiagnosticsBridge` + `XCTestRunnerBootstrapper` now track the latest `xctest_runner.stage` token and surface it directly on timeout (`启动超时（卡在 stage=xxx）`) as well as in the Drawer diagnostic readout box, with unit test coverage in `XCTestRunnerClientTests`.

## [0.2.1] - 2026-12-19

### Fixed
- **Fixed iOS 27 `KairosRunner` launch failure (`CoreDevice` `listapps` missing `requireContainerAccess`)**:
  - Real-device `kairos-diagnostics.jsonl` logs on iPhone Duo (iOS 27.4) revealed `com.apple.coredevice.feature.listapps` rejected `idevice`'s `AppServiceClient::list_apps` with `NSCocoaErrorDomain code 4865: "Expected to find key requireContainerAccess."`.
  - Patched `idevice`'s `AppServiceClient::list_apps` in `Scripts/devicehub/build-pairing.sh` to send iOS 27's required keys (`requireContainerAccess: false`, `includeAppGroupIdentifiers: false`, `includeContainerPaths: false`) with resilient `#[serde(default)]` deserialization on `AppListEntry`, plus an automatic DVT `ApplicationListingClient` (`com.apple.instruments.server.services.device.applictionListing`) fallback so runner path discovery never depends on a single CoreDevice schema.
  - Fixed `dvt/xctest` `build_launch_env` on iOS 17+/27: removed the erroneous literal `$` prefix on `DYLD_FRAMEWORK_PATH`/`DYLD_LIBRARY_PATH`, included `/System/Developer/Library/PrivateFrameworks`, omitted nonexistent `/Developer/usr/lib/libMainThreadChecker.dylib` on iOS 17+ (`MTC_CRASH_ON_REPORT=0`), trimmed trailing `/` and optional `file://` prefix from `runner_app_path`, and added `com.apple.dt.testmanagerd.remote.automation` fallback + granular stage diagnostics in `run_over_rsd`.
- **Immediate Runner Error Surfacing & Loopback Hardening**:
  - `XCTestRunnerClient`'s default `URLSessionConfiguration.ephemeral` now sets `connectionProxyDictionary = [:]` so Shadowrocket / system HTTP/SOCKS proxies never intercept `http://127.0.0.1:8789`.
  - `DeviceHubFFIDiagnosticsBridge` + `XCTestRunnerBootstrapper` now immediately short-circuit on Rust launch/bootstrap errors (instead of waiting 15s for a generic timeout) and display actionable root-cause diagnostics plus a one-tap「重试」button in the Drawer phone card, while expanding cold-start UI testing poll budget to 30s.

## [0.2.0] - 2026-12-19

### Added
- **On-Device `dvt/xctest` + `KairosRunner` (`io.haipro.kairos.runner`) UI Automation Engine**:
  - Added UI Testing Bundle target `KairosRunner` (`KairosRunner-Runner.app`) with a zero-dependency `Network.framework` (`NWListener`) JSON HTTP server on `127.0.0.1:8789` (`/health`, `/tap`, `/doubleTap`, `/longPress`, `/drag`, `/type`, `/key`, `/home`, `/shutdown`), supporting native iPhone Duo folded/unfolded screens and full Unicode / Chinese text input via `testmanagerd` / `XCTRunnerDaemonSession`.
  - Enabled `idevice`'s `xctest` feature in `Scripts/devicehub/build-pairing.sh`, added `run_over_rsd` reusing the active RemotePairing RSD tunnel (`AppServiceClient` + `dtservicehub` + `com.apple.dt.testmanagerd.remote`), and exported `dh_start_xctest_runner` / `dh_stop_xctest_runner` in `DeviceHubFFI.xcframework` (`arm64 iOS 27 + arm64 Simulator 27`).
  - Added `XCTestRunnerClient` & `XCTestRunnerBootstrapper` in `KairosDriver` with full unit tests, and routed all touch, gesture, key, Home, and native Chinese/Unicode text actions through `XCTestRunnerClient` in `DeviceHubPhoneConnection` + `DriverPhoneControl` while preserving `DeviceHub` high-speed `getdisplayinfo` + `screencaptureservice`, `RemoteIO + Mode.default` voice, PiP Chinese/red-box annotations, Dynamic Island, and auto-connect loopback.
  - Surfaced live `XCTest Runner 就绪 / 正在拉起 / 未安装 Runner` status in the Drawer phone card and `KairosLogStore`.

### Removed
- Removed the legacy `HidAuthSession` (`displayservice` media-stream authentication path) from `DeviceHubFFI`, permanently eliminating `CoreDeviceError 9022` and `dtuhidd` input blockers.

## [0.1.13] - 2026-12-19

### Added
- **Virtual HID Absolute Pointer Cursor Highlight (`DeviceHubFFI` + `idevice` + Swift)**:
  - Extended `UniversalHidServiceClient` (`Scripts/devicehub/build-pairing.sh`) with `create_pointer_service()` (Usage Page `0x01`, Usage `0x02` Mouse / Physical Pointer, 16-bit absolute X/Y) and `send_pointer_abs()`.
  - Exported `dh_pointer_move` and `dh_pointer_highlight` from `DeviceHubFFI` and wired orientation-aware normalized coordinate mapping in `DeviceHubPhoneConnection`.
  - Strictly non-fatal with structured diagnostics (`hid_pointer=registered` / `hid_pointer=unavailable ... fallback=pip_red_box`) so unsupported iOS descriptors never impact the touch channel or session stability.
- **Cross-App Picture-in-Picture Real-Time Chinese + Red-Box Annotation Window (`KairosPiPAnnotationRenderer` + `KairosPiPController`)**:
  - Added `KairosPiPAnnotationRenderer` (`720×280` `CVPixelBuffer -> CMSampleBuffer`, light-paper `#F7F7F9` canvas, ink `#1B1B1B` multi-line Chinese typography, `#FF5A1F` cropped red-box / target-ring thumbnail overlay).
  - Added `KairosPiPController` using `AVPictureInPictureController` + `AVSampleBufferDisplayLayer` (`canStartPictureInPictureAutomaticallyFromInline = true`, 1fps keepalive while active, clean teardown on stop & `applicationWillTerminate`, zero `AVAudioSession` interference).
  - Added a "画中画标注浮窗" toggle in `KairosDrawerSheet` (enabled by default).
- **Coordinate Highlight Protocol Extraction (`KairosBrain`)**:
  - Added `LiveScreenRegion` and `.screenHighlight(region:label:)` to `LiveBrainEvent`; `ChatGPTSkydiveBrain` now extracts normalized coordinates from `computer.rect`, `computer.move`, `computer.click`, `computer.ink`, and `computer.label*` and fans them out to HID pointer highlight, PiP red-box overlay, and Live Activity.

## [0.1.12] - 2026-12-19

### Fixed
- **Eliminated `CoreDeviceError 9022` ("A phone or VoIP call is currently in progress") across all third-party apps (e.g. Renma) by replacing WebRTC's default `VoiceProcessingIO` VoIP unit with custom `kAudioUnitSubType_RemoteIO` (`SkydiveAudio`)**:
  - Added Objective-C `SkydiveAudio` (`RTCAudioDevice`) and `SkydiveWaveform.h` (derived from `JuanQuenga/skydive-ios`, Apache-2.0) via `App/Sources/KairosApp-Bridging-Header.h`, injected into `RTCPeerConnectionFactory(encoderFactory:decoderFactory:audioDevice:)`.
  - Replaced `RTCAudioSession` + `AVAudioSession.Mode.voiceChat` in `SkydiveWebRTCTransport` (and updated `KairosAudioSessionManager` + `KairosAppCoordinator`) with `AVAudioSession.Category.playAndRecord`, `mode: .default`, `options: [.defaultToSpeaker, .allowBluetoothHFP, .mixWithOthers]`, 48 kHz / 10ms IO buffer, and clean `stopCapture()` + `setActive(false, options: [.notifyOthersOnDeactivation])` on pause, stop, and termination.
  - Wired `SkydiveAudio.waveformSnapshot` into the main-screen micro-waveform so real RemoteIO PCM levels drive the audio meter alongside WebRTC RTP telemetry.
  - Preserved all v0.1.11 `DeviceHubFFI` protections (`257/258` dual-screen HID surface selection, `video_only`-first + `audio -> video` fallback, non-fatal HID guards).

### Added
- **Screen-text annotation feedback (`computer.label` / `computer.label.updated` / `computer.ink`)**:
  - `ChatGPTSkydiveBrain` now parses and emits `.annotation(text:kind:)` events for `computer.label`, `computer.label.updated`, and `computer.ink` (`text` / `text1`, including `[done]` and `[help]` prefixes), while keeping immediate `succeeded` receipts for `computer.rect`, `computer.clear`, and `computer.annotations.clear`.
  - Wired `.annotation` through `LiveBrainActionModel` -> `KairosAppCoordinator` -> `KairosLiveActivityController` (Dynamic Island update + `AlertConfiguration` top banner for replies/done/help so full feedback is visible inside third-party apps), main-screen status capsule, and `KairosLogStore`.

## [0.1.11] - 2026-12-19

### Fixed
- **Root-caused and eliminated `DeviceHubError.secureConnectionFailed (error 16)` & `notReady` disconnect on `pressHome` during active WebRTC voice sessions (`DeviceHubFFI`)**:
  - `pressHome` (`ControlCommand::HardwareButton`, routed to `IndigoHidClient`) no longer triggers `HidAuthSession::ensure_active()`; only `Touch` and `Keyboard` (`UniversalHidServiceClient`) enter `HidAuthSession`.
  - `HidAuthSession::ensure_active()` now attempts **video-only** `displayservice` media stream first (zero audio session impact, avoiding iOS `CoreDeviceError 9022: "A phone or VoIP call is currently in progress on the device."` when WebRTC `RTCAudioSession` is active), falling back to `audio -> video` only when video-only fails for non-VoIP reasons.
  - `HidAuthSession` and single HID command failures are now strictly non-fatal in `run_png_input_probe`: they emit structured `DeviceHubFFI` diagnostics and fall back cleanly instead of terminating the `DeviceHub` session with `secureConnectionFailed (error 16)`.
- **Active-display `name` matching & immediate fold/unfold HID surface refresh (`DeviceHubFFI`)**:
  - `ActiveDisplayInfo` now also parses `name` (e.g. `LCD-1`), and `pick_touch_service_id` matches `uniqueId` first (e.g. `987-654-321` -> `257`, `123-456-789` -> `258`), then `name`, before primary/secondary digitizer fallback.
  - Within the `4.5s` `HID_AUTH_IDLE_MS` window, `run_png_input_probe` now checks `auth.active_display_id != Some(current_display_id)` and refreshes `touch_service_id` immediately whenever the active display changes (fold/unfold).

## [0.1.10] - 2026-12-19

### Fixed
- **Dynamic active-display `displayID` & `UniversalHidService` touch surface (`_ServiceID`) discovery (`DeviceHubFFI` + `idevice`)**:
  - `getdisplayinfo` parsing now extracts the active, backlit display's `uniqueId`, real integer `displayID`, `primary` flag, and `currentOrientation` / `nativeOrientation` (no more blind `[2, 1, 0]` guessing or `id.contains("1")` misdetection).
  - Added `UniversalHidServiceClient::send_touch_on` / `tap_on` targeting the dynamically selected Digitizer (`PrimaryUsagePage == 0x0D`) surface from `list_connected_services()` (preferring the secondary surface on unfolded `LCD-1`, falling back to `257` on single-screen).
  - Strict upstream `audio -> video` `displayservice` authentication order with the real `displayID` + `300ms` settle + `UniversalHidServiceClient` reconnect and surface enumeration; `HID_AUTH_IDLE_MS = 4500ms` with active-touch guard and explicit error propagation (never silently returning `Ok` on failure).
  - Exported `dh_set_diagnostic_callback` from `DeviceHubFFI` into `KairosLogStore` so surface enumeration, `displayID`, and `hid_auth_stream` telemetry are directly visible in-app.
- **Eliminated permanent DVT black-screen lockup on unfolded iPhone Duo (`LCD-1`)**:
  - CoreDevice `screencaptureservice` capture failures on a secondary display (`LCD-1`) now immediately refresh `active_display` and reconnect CoreDevice instead of permanently falling back to DVT (which only captures the turned-off outer `LCD-0` black frame).
- **Fixed `DisplayGeometry` / `Screenshot` race and iPhone Duo `landscapeRight` (`2853×2007`) coordinate mapping**:
  - `run_png_input_probe` now strictly emits `DisplayGeometry` (with native portrait pixel size and real orientation) BEFORE `Screenshot`, and `RemoteSessionOperation` preserves `displayGeometry.orientation` and `displayGeometry.pixelSize` instead of hardcoding `.landscapeLeft`.
  - Removed the `v0.1.8` `.portrait` override in `DeviceHubPhoneConnection.send(_:)`, ensuring Dock WeChat `(0.949, 0.613)`, center taps, and horizontal swipes map accurately on unfolded `LCD-1`.
- **Fresh post-action frame guarantee & `PixelDiffScreenSettling`**:
  - `DeviceHubPhoneConnection.capture` now waits for a frame strictly newer than `lastHIDDispatchedAt` (up to 1.5s), and `PixelDiffScreenSettling` replaces `ElementListSettling` so screen transitions, popups, and dropdown menus settle visually before observation.
- **Full-scenario Action vocabulary, receipt state machine, and System Prompt SOP**:
  - Added `.drag(fromX:fromY:toX:toY:duration:)`, `.longPressPoint`, `.doubleTapPoint`, `.key(SpecialKey)` (`backspace`/`delete`/`escape`/`tab`/`space`/arrows), no-op `computer.clear`/`computer.rect`, anchored `computer.scroll` (removed `?? command["y"]` bug), Spotlight `0.5, 0.30 -> 0.5, 0.77` drag, `\n`-splitting + non-ASCII `RecoverableActionError` in `computer.text`, and Spotlight fallback for `Action.open(app:)`.
  - `LiveBrainActionModel` / `AgentLoop` now track per-command execution outcomes (so `abandonReply()` never overwrites earlier succeeded actions), bind `heldActions` to decode-time `modelViewport`, flush Skydive receipts immediately after action completion + settling, and extend `skydiveIdleTimeout` to `6.0s` (refreshed on `computer.label` and audio).
  - Upgraded `ChatGPTAccount` System Prompt with full-scenario SOP for popups, dropdowns/`UIMenu`/Pickers, Control/Notification Center edge drags, keyboard dismissal, Chinese pinyin input, and no-change retry.

## [0.1.9] - 2026-12-19

### Fixed
- **Fixed persistent silent microphone (`micLevel = 0.00`) in v0.1.7–v0.1.8 by restoring balanced `RTCAudioSession` lifecycle & fully lazy `DisplayServiceClient`**:
  - Root cause #1 (`SkydiveWebRTCTransport.swift`): Starting in v0.1.7, `connect()` unconditionally called `disconnect()` -> `releaseSystemAudioSessionNow()` on cold start, invoking raw `AVAudioSession.sharedInstance().setActive(false, options: [.notifyOthersOnDeactivation])` before `RTCAudioSession` was ever activated, and then called `configureRTCAudioSession(activate: true, ...)` twice (imbalanced `activationCount = 2`). `connect()` now skips teardown on cold start, tracks `isRTCAudioActive` so `setConfiguration(..., active: true)` is strictly balanced 1:1, never bypasses `RTCAudioSession` with raw `AVAudioSession.setActive(false)` during connect/pause/disconnect, and reserves `releaseSystemAudioSessionOnExit()` strictly for `applicationWillTerminate` and full `stopSession()`.
  - Root cause #2 (`Scripts/devicehub/build-pairing.sh`): Even without calling `start_media_stream`, eagerly opening `DisplayServiceClient::connect_rsd` at `autoConnect` startup woke iOS's `displayservice` XPC daemon before WebRTC initialized. `HidAuthSession` is now 100% lazy — zero `DisplayServiceClient` connection at startup/idle (matching v0.1.6's verified working state), connecting on-demand only when an actual HID command arrives and dropping `client = None` after the 1.2s HID burst finishes.

## [0.1.8] - 2026-12-19

### Fixed
- **Fixed silent microphone input (`micLevel = 0.00`) in v0.1.7 caused by always-on `displayservice` audio stream**:
  - Real-device `kairos-diagnostics.jsonl` telemetry proved that holding `com.apple.coredevice.displayservice`'s audio+video media stream open permanently from launch (`autoConnect`) caused iOS `mediaserverd`/`AVConference` to hijack system audio and feed all-zero PCM silence to WebRTC's `VoiceProcessingIO` microphone track (`micLevel = 0.00`, Opus silence rate ~1.78 KB/s) despite `RTCAudioSession` reporting `active: true, audioEnabled: true`.
  - Refactored `DeviceHubFFI`'s `run_png_input_probe` (`HidAuthSession`) to keep only the RSD `DisplayServiceClient` connected at idle (zero audio impact), attempt **video-only** `start_media_stream` first on-demand (4s timeout, prioritizing the active display ID) with a 1.2s burst-scoped fallback if needed, and log the exact mode and matched `display_id`.
- **Fixed 90° mis-rotated touch coordinates on unfolded iPhone Duo (`LCD-1 2853×2007`)**:
  - In PNG probe mode, `.screenshot` frames already carry displayed-orientation pixel dimensions (`2853×2007`), while `DeviceHubKit` synthesizes `.landscapeLeft` purely from `height < width`. `DeviceHubPhoneConnection.send(_:)` now skips redundant rotation mapping whenever the displayed image dimensions already match `meta.pixelSize`.
- **Automatic WebRTC `RTCAudioSession` interruption recovery (`AudioSessionRecoveryPolicy`)**:
  - Added `AVAudioSession` interruption, route-change, and media-services-reset observers in `SkydiveWebRTCTransport`, plus a debounced post-HID-burst recovery check (`1.6s` after the last HID command) so WebRTC microphone capture recovers immediately even if interrupted while backgrounded, while strictly never re-grabbing the mic when paused.
- **Session lifecycle, auto-connect & real quota hardening**:
  - `pauseSession()` now pauses `screenPump` frame pushing; `startSession()` guards「正在连接 Skydive…」against premature overwrite by `AgentLoop`'s initial `.listening` status.
  - `autoConnectIfEligible` always releases `inFlight` if `connect()` exits early or throws, and `stopSession()` preserves an active loopback tunnel serving DeviceHub.
  - `GeminiLiveDuplexBrain` now records positive `usageMetadata` deltas (preventing quadratic accumulation and duration double-billing), uses an `.ephemeral` uncached `URLSession` for `GeminiQuotaProbe`, and removes the hardcoded `$100` balance denominator in the Gemini card.
  - `ChatGPTAccount.fetchUsageQuota()` no longer triggers `logout()` on passive refresh failure, and quota refresh timestamps only advance on non-transient results.

## [0.1.7] - 2026-12-19

### Fixed
- **Fixed silent HID touch/swipe drop on iPhone Duo (`dtuhidd` authentication gate + orientation mapping)**:
  - iOS's `dtuhidd` (`com.apple.coredevice.hid.universalhidservice`) silently drops all synthetic touch and keyboard reports unless a `com.apple.coredevice.displayservice` media stream is active (whereas `IndigoHidClient` Home button bypassed that gate). `DeviceHubFFI`'s `run_png_input_probe` now starts and holds open a lightweight `DisplayServiceClient` audio+video media stream (trying display IDs `1`, `2`, `0` and discarding RTP) for the lifetime of the session, and refreshes device orientation periodically.
  - `DeviceHubPhoneConnection.nativeCommand` now maps displayed fractional coordinates through `RemoteCoordinateMapper` using `frame.metadata.pixelSize` and `frame.metadata.orientation`, preventing coordinate rotation offsets and `.invalidCoordinate` rejections on landscape / unfolded iPhone Duo screens.
- **Clean microphone & Dynamic Island release on app termination and pause**:
  - Wired `UIApplicationDelegateAdaptor` (`applicationWillTerminate`) to synchronously disable `RTCAudioSession`, call `AVAudioSession.sharedInstance().setActive(false, options: [.notifyOthersOnDeactivation])`, stop any embedded tunnel, and end all active `Activity<KairosActivityAttributes>` instances with `.immediate` dismissal (bounded 0.8s wait) so Dynamic Island never lingers and WeChat IME / third-party voice input regains the mic immediately.
  - Cold start also clears any stale Live Activities from prior force-quits, and pausing/stopping a session releases `RTCAudioSession` + `AVAudioSession` immediately.

### Added
- **Zero-touch automatic loopback connection on launch & foreground resume (`PhoneAutoConnectController`)**:
  - When the device already has a saved pairing, Kairos automatically connects on app launch (`bootstrap()`) using the saved dual-channel loopback mode, and silently reconnects on foreground resume (`scenePhase == .active`) with re-entrancy protection and exponential backoff.
  - Manually tapping「断开」pauses auto-reconnect until the user taps「连接」/「配对」or relaunches the app; all triggers and outcomes are logged to `KairosLogStore`.
- **Real ChatGPT weekly remaining quota & real Gemini key/usage readout**:
  - Fetches real ChatGPT weekly remaining percentage and reset time from `https://chatgpt.com/backend-api/wham/usage` using the signed-in OAuth session (throttled on drawer open, with manual tap-to-refresh) and renders a restrained 4pt ink progress bar (orange only when `< 20%`).
  - Removed the placeholder `$100` balance on the Gemini card: now probes `GET /v1beta/models?pageSize=1` for real key validity / rate-limit headers, accumulates real `usageMetadata` tokens and USD spend, and shows `未配置 Key` when no key is stored.

## [0.1.6] - 2026-12-19

### Fixed
- **Fixed pitch-black screenshots on unfolded iPhone Duo (`DeviceHubFFI` active display discovery)**:
  - On foldable iPhone Duo (iOS 27.3), Display 1 (`LCD`, primary, `1398×2034`) has its backlight turned off while unfolded, whereas Display 2 (`LCD-1`, `2853×2007` landscape) is `active: true` / `backlightState: activeOn`. Passing `None` for `displayUniqueID` caused CoreDevice `screencaptureservice` to capture the turned-off outer screen (37 KB solid black PNG), leaving OpenAI Skydive blind and unable to see or tap app icons like WeChat.
  - `DeviceHubFFI` now queries `com.apple.coredevice.feature.getdisplayinfo` over RSD to select the active, lit display's `uniqueId`, passes it to `ScreenCaptureServiceClient::take_screenshot`, and refreshes it periodically (and on capture errors) so folding/unfolding mid-session switches displays seamlessly.
- **Synchronized Skydive viewport & coordinate mapping on fold/unfold**:
  - `KairosAppCoordinator.startScreenPump` now syncs `LiveBrainActionModel` and `ChatGPTSkydiveBrain`'s `SkydiveCommandDecoder` immediately whenever the live `DeviceHub` frame geometry changes (e.g. `1398×2034` ↔ `2853×2007` → `720×1048` ↔ `720×506`), preventing stale viewport clamping on the first tap after unfolding.
  - Clamped `DeviceHubPhoneConnection.nativeCommand` target pixel coordinates to `[0, width-1] × [0, height-1]` to prevent edge-tap `.invalidCoordinate` errors.
- **Enabled Return/Enter key delivery & smoother multi-step turns**:
  - Wired `.enter` (`computer.press` `key: "enter"` / `"return"`) through `DriverPhoneControl` → `DeviceHubPhoneConnection.pressReturn()` (`.keyTap(.return, modifiers: [])`) so Spotlight search + Enter works end-to-end.
  - Increased `skydiveIdleTimeout` from `2.2s` to `3.5s` and logged `computer.label` text for diagnostics.

## [0.1.5] - 2026-12-19

### Fixed
- **Eliminated `"Command was not issued."` & `"Expected a valid computer-profile event."` disconnects in ChatGPT Skydive**:
  - `ChatGPTSkydiveBrain.commitAudioTurn` is now a no-op so Kairos never sends invalid `conversation.item.create` events over Skydive's computer-profile DataChannel 0.
  - `ChatGPTSkydiveBrain` tracks active session `issuedCommandIDs` and session-relative microsecond timestamps, filtering out any stale/unissued `command_id` across reconnects so `"Command was not issued."` cannot occur.
  - `LiveBrainActionModel` now clears `pendingReceipts` and `heldActions` on connect/disconnect/shutdown, sends the settled post-action screen frame *before* flushing `computer.command.results`, and records receipts only after actions are yielded to `AgentLoop` (with `execution_failed` reply if a phone action fails mid-batch).
  - Added clean Skydive quiet-idle turn completion (`skydiveIdleTimeout`) so `AgentLoop` returns smoothly to `.listening` after single-step commands like「返回桌面」instead of looping or hanging in「思考中」.
- **Supported `computer.label`, no-op receipts, and non-fatal DataChannel errors**:
  - `SkydiveCommandDecoder` now recognizes `computer.label` (no-op) and `computer.hotkey` (`spotlight`); `ChatGPTSkydiveBrain` immediately acknowledges no-op commands (`computer.label`, `computer.move`, `computer.inspect`) with `succeeded` and unknown commands with `execution_failed` instead of failing or stalling.
  - Non-fatal DataChannel `"error"` events while the channel remains open no longer tear down the WebRTC call or turn the home screen red; fatal disconnects (`session.closed`, ICE/DC close) now cleanly tear down `liveModel`, `loop`, and `screenPump` so no zombie WebRTC session lingers in the background.

## [0.1.4] - 2026-12-19

### Fixed
- **Eliminated silent "Listening" stalls in ChatGPT Skydive**: `KairosAppCoordinator` no longer sets `.listening` before WebRTC handshake finishes or swallows signaling/ICE/DataChannel errors into a transient toast; connection failures, missing login, or mid-session disconnects now transition immediately to `.error` with the exact cause (HTTP status, ICE state, or error message).
- **Fixed `RTCAudioSession` + remote audio pipeline in `SkydiveWebRTCTransport`**: Properly locks and activates `RTCAudioSession` (`.playAndRecord` + `.voiceChat` + `.defaultToSpeaker` + `.allowBluetoothHFP` + `.mixWithOthers`) without conflicting with a separate `AVAudioSession` activation, attaches a full `RTCPeerConnectionDelegate` for ICE/connection state monitoring and remote audio track enablement, pushes an initial screen frame on connect, and polls WebRTC `media-source` / RTP stats to drive real-time microphone energy on the home screen.
- **Fixed non-Skydive voice pipelines (`Qwen-Omni` / `Gemini Live` / `Local`)**: `QwenOmniRealtimeBrain.commitAudioTurn` now sends `input_text` directly without deadlocking on an empty `input_audio_buffer.commit` when using on-device ASR, and `KairosSpeechListener` adds a 1.1s silence endpointing timer so utterances finalize promptly.
- **Always-detailed `DeviceHubPhoneConnection.describeError`**: Includes `MediaFailureProbe` events, decoder configuration, and `NSUnderlyingErrorKey` chains across all `DeviceHubError` cases.

### Added
- **Real-time diagnostic log system (`KairosLogStore` / `KairosLog`)**: Thread-safe ring buffer + JSONL disk persistence with automatic secret redaction (Bearer tokens, cookies, JWTs, API keys) across 6 channels (`WebRTC`, `Audio`, `Brain`, `Device`, `Loop`, `Error`).
- **Drawer diagnostic console (`KairosLogConsoleView`)**: Collapsed-by-default「实时诊断日志」paper card in the drawer with inline preview and a full-screen console sheet supporting category filter pills, keyword search, auto-scroll, one-tap copy, `.jsonl` share export, and clear.
- **Minimalist live mic level indicator**: 5-bar micro-waveform beside「聆听中」and enhanced orb aura response driven by real microphone energy (WebRTC `audioLevel` or `AVAudioEngine` RMS).

## [0.1.3] - 2026-12-19

### Fixed
- Bumped `idevice`'s `CORE_SERVICE_VERSION` from `443.18` to `651.32` in `Scripts/devicehub/build-pairing.sh` to match iOS 27.3 `CoreDevice-651.32` (`enforcingCoreDeviceVersionChecks: true`), fixing `screenshot_capture_failed` (`DeviceHubError.decoderFailed`, error 18) on iPhone Duo (iOS 27.3).
- Enabled `idevice`'s `dvt` feature and added an automatic seamless fallback in `run_png_input_probe` from CoreDevice `com.apple.coredevice.screencaptureservice` to DVT `com.apple.instruments.server.services.screenshot` (`com.apple.instruments.dtservicehub`) with transient retry tolerance (up to 5 consecutive errors) so unfolded iPhone Duo or CoreDevice capture hiccups never kill the session.
- Enriched `DeviceHubPhoneConnection.describeError` with `MediaFailureProbe` event details when `DeviceHubError.decoderFailed` occurs.

## [0.1.2] - 2026-12-19

### Fixed
- Added missing `NSBonjourServices` (`_remotepairing-pairable-host._tcp`, `_remotepairing._tcp`, `_remotepairing-manual-pairing._tcp`) to `App/Info.plist` / `project.yml` so iOS allows DeviceHub Bonjour pairing advertisement and 6-digit pairing code generation.
- Fixed hardcoded `CFBundleShortVersionString` / `CFBundleVersion` (`1.0` / `1`) in app and extension `Info.plist` files to use `$(MARKETING_VERSION)` / `$(CURRENT_PROJECT_VERSION)`, and added `SKIP_INSTALL: YES` to both extension targets.
- Added bounded timeouts, `fetchLastDisconnectError()`, `os.Logger` tracing, and live step-by-step progress callbacks in `CellUseTunnelController` and `DeviceHubPhoneConnection` so VPN preference loading/saving/starting and pairing never hang silently.
- Surfaced exact `NSError` (`domain`, `code`, `localizedDescription`) and real-time stage progress directly in the Drawer's「这台 iPhone」card instead of swallowing errors into a generic retry hint.
- Ensured cancelling mid-startup calls `tunnel.disconnect()` cleanly.

## [0.1.1] - 2026-12-18

### Fixed
- Skipped starting the embedded VPN during pairing when an external proxy (e.g. Shadowrocket) is active, reusing its kernel `utun` route to `10.7.0.1`.

## [Unreleased]

### Added
- UI v2: light paper design system (`KairosTheme`, `KairosGlassOrb` porcelain cradle, home, drawer,
  Live Activity) and the v2 app icon (`Scripts/make-app-icon-v2.swift`).
- Real ChatGPT Skydive transport: `SkydiveWebRTCTransport` (stasel/WebRTC 159.0.0; mic + screen
  tracks, negotiated DataChannel 0) and `ChatGPTAccount` (device-code and browser PKCE sign-in,
  refresh, SDP exchange). The drawer has ChatGPT sign-in / sign-out.
- Real-device driver: `DeviceHubPhoneConnection` (DeviceHub + Rust idevice bridge) as the
  `PhoneControlDriver`: 6-digit Developer Mode pairing, live frames, touch, text and Home.
  `Scripts/bootstrap-devicehub.sh` fetches and builds it (resolves the rustup toolchain itself).
- Original vector glyphs drawn in code (`KairosBrandGlyphs.swift`) for the four brains, Fish Audio,
  native / on-device voice, loopback and recording: in the home status capsule, the brain cards,
  the drawer group headers, a new voice-engine picker and the API key rows. Light and dark adaptive.
- Realtime actions issued between turns are replayed when the next turn opens (4 s freshness).

### Changed
- The app target requires iOS 27 (DeviceHubKit); the five packages still support iOS 17 / macOS 14.
- The OpenAI API-key slot is gone: ChatGPT Skydive signs in with a ChatGPT account.

### Fixed
- A 1–2 px dot at the centre of the orb: the core's apex normal had the opposite sign of its first
  ring, so the interpolated normal crossed zero and `normalize()` produced NaN.

## [0.1.0] - 2026-12-18

### Added
- Five Swift packages: `KairosTunnel` (dual-channel loopback + packet tunnel), `KairosDriver`
  (phone-control seam, input delivery, rotation-safe rendering), `KairosBrain` (ChatGPT Skydive,
  Qwen-Omni realtime with a sliding window, Gemini Live with a `$100` quota ledger, local VLM;
  JSONL diagnostics), `KairosLoop` (AI-native agent loop, 3-second risk countdown), `KairosSpeech`
  (AEC audio session, TTS router with Fish Audio fallback, passive screen recorder).
- `KairosAppCoordinator` wires the packages end to end. It also adapts realtime brains to the loop,
  bridges the loop to `PhoneControlDriver`, and adds a Keychain secret store, on-device speech with
  voice-processing AEC, a bypass audio mix for recordings, and Live Activity Stop / Cancel.
- Minimal home screen (glass orb, status capsule, floating dock) and a progressive drawer
  (brains, loopback, voice, recording, cost ledger, API keys).
- Original app icon (light / dark / tinted) and Metal glass orb, generated in code.
- Ad Hoc packaging script with cloud-managed signing and an `itms-services` manifest.
- Open-source docs, CI (package tests, unsigned simulator + device builds, `Scripts/scan-repo.sh`), issue and PR templates.

### Removed
- The unused `group.io.haipro.kairos` App Group entitlement. No code read it, and App Store Connect
  API keys cannot manage App Groups (`xcbuild/v1/appGroups` answers 401), which blocked
  cloud-signed Ad Hoc exports.
