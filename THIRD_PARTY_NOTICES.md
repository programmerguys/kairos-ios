# Third-party notices

Kairos is Apache-2.0. Two Apache-2.0 projects contributed code; two more dependencies are fetched
at build time (not vendored in git). Every derived file has a header
naming its origin. The tables below list the changes, as Apache-2.0 §4(b) requires.

**No upstream Skydive or Stardive icon, mark or artwork is included.** Both upstreams exclude their branding from the
license. The Kairos app icon (`Scripts/make-app-icon.swift`, v2: `Scripts/make-app-icon-v2.swift`) and the 3D glass orb
(`App/Sources/Base/KairosOrbGlass.swift`) are original and generated in code. Provider brand icons (`BrandOpenAI`,
`BrandQwen`, `BrandGemini`, `BrandFishAudio` in `App/Resources/Assets.xcassets`) come from **LobeHub Icons (`@lobehub/icons`, MIT)**.

## cell-use / skydive-ios: Apache License 2.0

Source: https://github.com/JuanQuenga/skydive-ios @ `ce85dbd412b9dce099df37ee8ad521fe42d0f4a9`
Copyright 2026 Raynan Wuyep and cell-use contributors.
License: `Licenses/cell-use-Apache-2.0.txt`. Upstream NOTICE: `Licenses/cell-use-NOTICE.txt`.
The upstream also depends on Device Hub iOS (MIT, `Licenses/DeviceHub-MIT.txt`); see below.

| File (this repo) | Upstream | Changes |
|---|---|---|
| `Packages/KairosTunnel/.../LocalPacketRoute.swift` | `Sources/CellUseTunnel/` | none |
| `.../CellUsePacketTunnelProvider.swift` | same | none |
| `.../CellUseTunnelController.swift` | same | none |
| `.../TunnelConfiguration.swift` | same | none |
| `Packages/KairosTunnel/Tests/.../LocalPacketRouteTests.swift` | `Tests/CellUseTunnelTests/` | module import renamed |
| `Packages/KairosDriver/.../PhoneInputDelivery.swift` | `Sources/CellUse/` | none |
| `.../PhoneAgent.swift` | same | doc comment: coordinates follow the current orientation |
| `.../PhoneActionRunner.swift` | same | `OrientationPolicy` (`.adaptive` default, `.portraitOnly` = upstream); a size change bumps `screenGeneration` and re-arms the frame fence instead of stopping; `InputCommand.screenGeneration` |
| `.../PhoneConnectionSetup.swift` | same | `requiresPortrait` (default `false`); landscape no longer reported as `portraitRequired` |
| `.../SkydiveRenderer.swift` | `Examples/CellUseDemo/` | public; follows the source's aspect (pool re-created on rotation, `geometryGeneration`); duplicate check compares visible row bytes only |
| `.../GlideCommands.swift` | `Examples/CellUseDemo/` | public; `GlideError` defined; `resize(width:height:)`; `verticalBounds` defaults to full screen (upstream 5.5%/5% kept as `.upstreamAppArea`); `NavigationFeedback.screenChanged(at:)` + `generation` |
| `Packages/KairosDriver/Tests/...` (3 files) | `Tests/CellUseTests/` | module import renamed; portrait-only tests opt into `.portraitOnly` / `requiresPortrait: true` |
| `App/Sources/Base/KairosOrbGlass.swift` | `Examples/CellUseDemo/SkydiveGlass.swift` | lighting shader kept; **mesh replaced** (the upstream traced the Skydive mark) by an original lens + ember core built from circles; texture generated in code instead of `SkydiveHero.png`; Kairos palette; refraction offset |
| `App/Sources/Base/KairosOrbBloom.swift` | `Examples/CellUseDemo/SkydiveBloom.swift` | renders `KairosOrbGlass` from the procedural texture; SwiftUI fallback orb instead of the Skydive emblem; shadow tint |
| `App/Sources/Integration/ChatGPT/ChatGPTBrowserLogin.swift` | `Examples/CellUseDemo/BrowserLogin.swift` | renamed; Kairos callback copy; Chinese errors |
| `App/Sources/Integration/ChatGPT/ChatGPTAccount.swift` | `Examples/CellUseDemo/GlideAccount.swift` | Kairos Keychain service (after-first-unlock); `onChange` instead of `@Observable`; session context describes Kairos, allows landscape, answers in the user's language, routes risky actions to `computer.confirm`; `ChatGPTSecretProvider` |
| `App/Sources/Integration/ChatGPT/SkydiveWebRTCTransport.swift` | `Examples/CellUseDemo/GlideLive.swift` | transport only (peer, mic + screen tracks, DataChannel 0, SDP via `ChatGPTAccount`); uses custom RemoteIO `SkydiveAudio` + `AVAudioSession.Mode.default`; command decoding moved to `KairosBrain.ChatGPTSkydiveBrain`, touch delivery to `AgentLoop`; no `timely()` / frame-age / portrait gates; rotation resizes the pixel pool |
| `App/Sources/Integration/ChatGPT/Audio/SkydiveAudio.{h,m}` | `Examples/CellUseDemo/SkydiveAudio.{h,m}` | custom `kAudioUnitSubType_RemoteIO` `RTCAudioDevice` replacing WebRTC's default `VoiceProcessingIO`; prefixed `Waveform` struct as `SkydiveWaveform` |
| `App/Sources/Integration/ChatGPT/Audio/SkydiveWaveform.h` | `Examples/CellUseDemo/Waveform.h` | prefixed `Waveform` / `waveformAppend` as `SkydiveWaveform` / `skydiveWaveformAppend` |
| `App/Sources/Integration/KairosLiveActivityController.swift` | `Examples/CellUseDemo/SessionActivity.swift` (alert & relevance pattern) | adapted `AlertConfiguration` top banner + relevance score for screen-text annotations (`computer.label` / `computer.ink`) |
| `App/DeviceHub/DeviceHubPhoneConnection.swift` | `Runtime/Sources/CellUseRuntime/CellUseConnection.swift`, `CellUseRuntime.swift` | the connection is Kairos' `PhoneControlDriver` (capture = newest frame as PNG, send = HID command); no portrait lock; embedded tunnel optional; Home button |
| `App/DeviceHub/ConnectionDiagnostics.swift` | `Runtime/Sources/CellUseRuntime/` | compiled into the app target |
| `App/DeviceHub/{RoutedNativeClient,VPNRouteCheck}.swift` | `Runtime/Sources/PhoneProbeRouting/` | compiled into the app target; `PhoneProbeCore` import dropped |
| `App/DeviceHub/ConnectionRoute.swift` | `Runtime/Sources/PhoneProbeCore/` | compiled into the app target |
| `Scripts/devicehub/bootstrap.py`, `build-pairing.sh`, `dependencies.json`, `devicehub-media-diagnostics.patch` | `Scripts/bootstrap.py`, `Scripts/build-glide-pairing.sh`, `dependencies.json`, `Patches/` | paths point at `Scripts/devicehub/` and the repo-root `.build/`; patch bytes unchanged (checksum pinned) |

## Device Hub iOS: MIT (fetched at build time)

Source: https://github.com/JaviSoto/device-hub-ios @ `1fcdfb0a6799b62f05625d0cbb359bec57256b94`
(pinned in `Scripts/devicehub/dependencies.json`, plus upstream skydive-ios' media-diagnostics patch and
its 6-digit pairing-code patch). License: `Licenses/DeviceHub-MIT.txt`. `Scripts/bootstrap-devicehub.sh`
clones it into the gitignored `.build/devicehub/` and builds its Rust `idevice` bridge
(`DeviceHubFFI.xcframework`, idevice is MIT). Its own license folder is bundled into the app.

## LobeHub Icons (`@lobehub/icons`): MIT

Source: https://github.com/lobehub/lobe-icons
Copyright (c) 2023 LobeHub.
License: `Licenses/lobe-icons-MIT.txt`.

Provider icons bundled as adaptive light/dark Image Sets in `App/Resources/Assets.xcassets` and
rendered by `App/Sources/Components/KairosBrandGlyphs.swift`:
- `BrandOpenAI.imageset` (`openai.png` light & dark)
- `BrandQwen.imageset` (`qwen-color.png`)
- `BrandGemini.imageset` (`gemini-color.png`)
- `BrandFishAudio.imageset` (`fishaudio.png` light & dark)

## WebRTC (stasel/WebRTC binary build): BSD-3-Clause (SPM)

Source: https://github.com/stasel/WebRTC @ `159.0.0` (exact pin, same as upstream skydive-ios).
Resolved by Swift Package Manager; the framework ships in the app bundle with its license.

## Stardive: Apache License 2.0

Source: https://github.com/DanielOu1208/stardive @ `815b8255fb0d6743f9f96d72a867d6915a1f0058`
Copyright 2026 Daniel Ou.
License: `Licenses/stardive-Apache-2.0.txt`. Upstream NOTICE: `Licenses/stardive-NOTICE.txt`.
(Stardive vendors iCTRL; no iCTRL code is included in Kairos.)

| File (this repo) | Upstream | Changes |
|---|---|---|
| `Packages/KairosLoop/Sources/KairosLoop/*` | `Core/AgentLoop/` | `LocalCommand` keyword interception removed (every utterance goes to the model); step/duration/cost limits removed; multilingual early start (≥4 CJK characters or ≥2 English words); any voice input cancels the risk countdown; Chinese status copy is mapped in the app |
| `Packages/KairosBrain/Sources/KairosBrain/{ActionLine,ActionLineParser,ActionPrompt,ModelCoordinates,Contract}.swift` | `Core/ActionModels/`, `Core/StardiveProtocol/` | merged into one package; prompt and coordinates extended for normalized-1000 realtime brains |
| `Shared/KairosActivityAttributes.swift` | `Shared/StardiveActivityAttributes.swift` | brain name, countdown, Kairos phases |
| `Shared/KairosIntents.swift` | `Shared/StopSessionIntent.swift` | adds `CancelConfirmationIntent`; posts `kairosStop/CancelRequested` |
| `ActivityExtension/KairosLiveActivity.swift` | `Widgets/StardiveLiveActivity.swift` (expanded card, countdown flow) and skydive-ios `Examples/SkydiveActivity/SkydiveWidget.swift` (compact layout idea) | obsidian glass styling, `#FF5A1F` cancel with live countdown, compact/minimal island states; no Skydive or Stardive artwork |

New Kairos code (not derived): `KairosLoopbackManager`, `PhoneControlDriver`, the four brain
clients (the Skydive WebRTC transport above is derived), `Scripts/bootstrap-devicehub.sh`, `KairosSpeech`, the whole app UI and `App/Sources/Integration/*`, scripts and tests.
