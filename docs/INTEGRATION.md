# Integration seams

```
KairosApp ──(composition root: App/Sources/Integration/KairosAppCoordinator.swift)
 ├─ KairosTunnel   KairosLoopbackManager.activate(for: ModelEgress) -> LoopbackDecision
 │                 CellUseTunnelController  ⇄  KairosTunnelExtension (CellUsePacketTunnelProvider)
 ├─ KairosDriver   PhoneControlDriver (protocol)  ← the developer-services driver plugs in here
 │                 PhoneActionRunner / PhoneAgent / PhoneInputDelivery / GlideCursor / SkydiveRenderer
 ├─ KairosBrain    LiveBrainProtocol ×4 (+ LocalQwenVLBrain is an ActionModel)
 │                 LiveBrainActionModel (app) adapts a realtime session to ActionModel
 ├─ KairosLoop     AgentLoop(phone: PhoneControl, model: ActionModel)
 │                 DriverPhoneControl (app) adapts PhoneControl -> PhoneControlDriver
 ├─ KairosSpeech   KairosAudioSessionManager · KairosTTSRouter · AutoScreenRecorder
 │                 KairosSpeechListener (app): VPIO mic, on-device ASR, native-voice playback
 └─ UI             App/Sources/{Views,Components,Theme,Base}; binds to KairosViewModelProtocol only
KairosActivityExtension ← Shared/KairosActivityAttributes.swift + Shared/KairosIntents.swift
                          (Stop / Cancel post .kairosStopRequested / .kairosCancelRequested)
```

## Loop contract (what KairosLoop implements)

1. `loopback.activate(for: model.egress)`: stop if `.unavailable(reason)` and show `reason.errorDescription`.
2. `driver.connect(deviceID:)`, then for each tick:
   `capture(runID:)` → `runner.offer(frame, inputReady:, now:)` → if true, `brain.nextAction(for: PhoneObservation)` →
   `runner.resolve` → `driver.perform(command)` → `runner.acknowledge(accepted:)`. Call `runner.tick(at:)` from a timer as well.
3. Rotation: the driver's `currentScreenSize` changes and the next frame comes in at the new size. The runner bumps
   `screenGeneration` and waits for `requiredFrames` new frames. `perform` refuses a command decided on the old size
   (`PhoneControlError.geometryChanged`); a gesture already in flight is cut short with `.releaseAll`. The session never disconnects.
   The reference loop is `KairosDriverTests.endToEndLoopKeepsRunningThroughRotation`.
4. Remote `computer.*` commands go through `GlideCursor.decode` → `PhoneAction`. Call `cursor.resize` and
   `NavigationFeedback.screenChanged` when the frame size changes.

## Loopback decision table (`.auto`)

| 10.7.0.1:49152 probe (300 ms) | model | other VPN up | result |
|---|---|---|---|
| reachable | any | any | `.externalProxy`: reuse it, never touch VPN prefs |
| unreachable | `.needsProxy` | any | `.proxyLoopbackMissing`: do not start ours (it would stop the proxy) |
| unreachable | `.domesticDirect` | no | start the embedded tunnel |
| unreachable | `.domesticDirect` | yes | `.foreignVPNWouldBeDisplaced` (policy `.yield`, default) / start it (`.displace`) |

`deactivate()` stops only a tunnel this manager started.

## What the coordinator does with each module

| Signal | From | To |
|---|---|---|
| partial / utterance / voice onset | `KairosSpeechListener` | `AgentLoop.handle(partial:)`, `handle(utterance:)`, `notifyVoiceActivityStarted()` |
| `AgentStatus` | `AgentLoop.statuses` | `sessionPhase` (UI) + Live Activity (countdown each second) |
| `TaskMetrics` | `AgentLoop.metrics` | `DiagnosticsTurnRecord` → `KairosDiagnosticsLogger` (JSONL export) |
| usage / voice / text | live brain events | cost ledger, Gemini quota bar, native playback on the mic engine (AEC reference), bypass mix |
| `say` / `done` text | `AgentStatus` | `KairosTTSRouter` when the voice engine is on-device / Fish Audio (or the brain has no voice) |
| phone frames | `DriverPhoneControl.onFrame` | `SkydiveRenderer` → `AutoScreenRecorder` (starts on the first frame) |
| Stop / Cancel | Live Activity intents | `stopSession()` / `cancelPendingConfirmation()` |

`phoneDriver` on the coordinator is the plug-in point for the developer-services runtime. Until it
is set, `observe` fails with "设备服务未接入" and the loop reports a phone error. Nothing is faked.
ChatGPT Skydive needs a WebRTC `SkydiveDataChannelTransport`. The build ships
`UnavailableWebRTCTransport`, which fails fast with a clear message.
