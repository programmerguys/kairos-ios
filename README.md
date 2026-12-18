# Kairos

**A voice-first agent that operates your own iPhone, from your iPhone.**
You say what you want; a multimodal model looks at the screen and taps, types and swipes for you,
on the device itself. No Mac in the loop, no cloud phone, no jailbreak.

[中文说明](#中文说明) · [Architecture](#architecture) · [Quick start](#quick-start) · [Privacy & security](#privacy--security) · [Contributing](CONTRIBUTING.md)

> Status: **early preview (0.1.x)**. The app, the loop, four brains and the speech stack are wired
> end to end and unit tested. The on-device developer-services driver (the part that actually
> moves the screen) plugs in through `PhoneControlDriver` and is not bundled yet: until it is,
> Kairos tells you so instead of pretending to act.

## What it does

- **Talk, don't tap.** One glass orb, one orange ring. Everything you say goes to the model. There
  is no keyword list and no hard step, time or cost cutoff.
- **Four switchable brains.** ChatGPT Skydive (realtime), Alibaba Qwen-Omni realtime, Gemini Live
  (with a live `$100` credit bar), or a free local VLM on a Mac on your LAN. Switching takes
  effect on the next turn.
- **A 3-second brake on risky steps.** When the model says an action is risky (pay, send, delete),
  Kairos counts down 3 seconds in the app and in the Dynamic Island. Any word you say, or tapping
  Cancel, stops it.
- **Hears you, not itself.** One audio engine with Apple's voice-processing I/O (hardware echo
  cancellation) for the mic and for the model's voice. Replies can also use on-device TTS or
  Fish Audio with whole-sentence buffering.
- **Costs in the open.** A per-turn ledger (tokens, latency, estimated cost) exportable as JSONL.
- **Optional screen recording.** Phone frames plus a bypass mix of your voice and Kairos's voice,
  saved to Photos. No second capture session is opened.

## Architecture

```mermaid
flowchart LR
  subgraph App["KairosApp (SwiftUI)"]
    UI["Home orb · drawer<br/>KairosHomeView / KairosDrawerSheet"]
    C["KairosAppCoordinator<br/>(KairosViewModelProtocol)"]
    K["KeychainSecretStore"]
    UI <--> C
    C --- K
  end
  subgraph Speech["KairosSpeech"]
    L["Mic + VPIO AEC<br/>on-device ASR"]
    T["KairosTTSRouter<br/>native · on-device · Fish Audio"]
    R["AutoScreenRecorder<br/>(bypass mix)"]
  end
  subgraph Loop["KairosLoop"]
    A["AgentLoop<br/>no keywords · no hard limits<br/>3 s risk countdown"]
  end
  subgraph Brain["KairosBrain"]
    B1["ChatGPT Skydive"]
    B2["Qwen-Omni realtime<br/>(sliding window)"]
    B3["Gemini Live<br/>(quota ledger)"]
    B4["Local VLM (LAN)"]
    D["Diagnostics JSONL"]
  end
  subgraph Driver["KairosDriver"]
    P["PhoneControlDriver<br/>PhoneInputDelivery · SkydiveRenderer"]
  end
  subgraph Tunnel["KairosTunnel"]
    LB["KairosLoopbackManager"]
    TE["Packet tunnel extension"]
  end
  Island["Live Activity / Dynamic Island"]

  L -- "partial · utterance · VAD" --> A
  A -- "ModelRequest" --> B1 & B2 & B3 & B4
  A -- "Action" --> P
  P -- "capture" --> A
  P --- LB
  LB --- TE
  C --> Island
  Island -- "Stop / Cancel intents" --> C
  B1 & B2 & B3 -- "voice · usage" --> C
  C --> T & R
```

| Package | Responsibility |
|---|---|
| `KairosTunnel` | Dual-channel loopback to the on-device developer-service address, plus the packet-tunnel provider |
| `KairosDriver` | `PhoneControlDriver` seam, bounded input delivery, rotation-safe frame rendering, remote command decoding |
| `KairosBrain` | The four brains behind one `LiveBrainProtocol`, action parsing, coordinates, cost and diagnostics |
| `KairosLoop` | The agent loop: look → ask → act → look again, early start while you speak, risk countdown, corrections |
| `KairosSpeech` | Audio session (AEC), TTS router with fallback, passive screen recorder |

The app target owns the composition root, `App/Sources/Integration/KairosAppCoordinator.swift`.
It is the only place concrete types meet. `docs/INTEGRATION.md` describes the seams.

### Dual-channel loopback

The phone-control session talks to a developer-service address on the device itself. iOS only
allows one VPN at a time, so Kairos picks one of two channels per session:

1. **Reuse an existing route.** If your proxy app (Surge, Shadowrocket, ...) already routes the
   address, Kairos probes it (300 ms) and uses it. Your VPN configuration is never touched.
2. **Embedded tunnel.** If nothing routes it and the active brain is reachable without a proxy,
   Kairos starts its own packet tunnel.

If the brain needs an overseas proxy and your proxy does not route the loopback, Kairos does
**not** replace your VPN (that would cut the brain off). It shows a one-tap rule snippet to add to
your proxy app instead. The drawer offers Auto / external proxy rules / built-in tunnel.

## Quick start

Requirements: macOS with Xcode 27 (Swift 6), [XcodeGen](https://github.com/yonaskolb/XcodeGen),
rustup (Homebrew is fine; `cargo` need not be on PATH), an iPhone on iOS 27. The five packages
alone still build and test on iOS 17 / macOS 14.

```sh
git clone <this repo> && cd kairos
for p in Packages/*; do (cd "$p" && swift test); done   # all package tests
Scripts/bootstrap-devicehub.sh                          # pinned DeviceHub + Rust idevice bridge -> .build/
xcodegen generate                                       # Kairos.xcodeproj is generated, not committed
open Kairos.xcodeproj
```

Run `KairosApp` on a simulator for the UI. On a device you need your own team and bundle IDs: set
`DEVELOPMENT_TEAM` and the `PRODUCT_BUNDLE_IDENTIFIER`s in `project.yml`. The packet tunnel
needs the Network Extension capability.

ChatGPT Skydive signs in with your ChatGPT account (drawer → ChatGPT 账号: browser or device code);
the OAuth session lives only in the Keychain. The real-device driver pairs once through Developer
Mode (drawer → 这台 iPhone → 配对, then type the 6-digit code in Settings ▸ Privacy & Security ▸
Developer Mode) and then connects over the 10.7.0.1 loopback. The Simulator has neither, so the
drawer shows the device link as unavailable there.

Other API keys are entered in the app (drawer → API Key 安全录入) and stored only in the iOS Keychain.
For the local brain, point `kairos.localQwen.endpoint` (UserDefaults) at your OpenAI-compatible
endpoint. The default is `http://kairos-mac.local:8080/v1/chat/completions`.

Ad Hoc builds for your own devices: `Scripts/release-ota.sh --check`, then
`Scripts/release-ota.sh --no-upload`. It archives, exports with cloud-managed signing through an
App Store Connect API key read at run time, verifies the profile and writes an `itms-services`
manifest. The OTA host and upload target come from your environment, never from the repo.

## Privacy & security

- **Keys stay on the device.** Provider keys live in the iOS Keychain
  (`AfterFirstUnlockThisDeviceOnly`). They are not hardcoded, not synced and not written to logs
  or diagnostics.
- **Screens go only to the brain you picked.** Screenshots are sent to that provider (or to your
  own Mac for the local brain) and are not stored by Kairos. Diagnostics contain timings,
  token counts and cost, never images or typed text.
- **Speech recognition runs on the device** when the system supports it.
- **Risky actions need a beat.** The model must announce them, and you get 3 seconds to stop them
  with your voice or a tap.
- **Your VPN is never replaced silently.** See *Dual-channel loopback*.

Report vulnerabilities privately: [SECURITY.md](SECURITY.md).

## Credits & license

Kairos is licensed under the [Apache License 2.0](LICENSE). It builds on two Apache-2.0
projects, [cell-use / skydive-ios](https://github.com/JuanQuenga/skydive-ios) and
[Stardive](https://github.com/DanielOu1208/stardive). Every derived file says so in its header.
[THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md) lists what was taken and what changed. No upstream
logo, icon or artwork is used: the app icon and the glass orb are original and generated in code
(`Scripts/make-app-icon.swift`, `App/Sources/Base/KairosOrbGlass.swift`).

---

## 中文说明

**Kairos：用说话来操作你自己的 iPhone。** 你说要做什么，多模态大模型看着屏幕替你点、输入、滑动，全程在手机本机完成，不需要 Mac、云手机或越狱。

- **只说不点**：主屏只有一颗玻璃光球和一个橙环。你说的每一句话都交给模型理解，没有关键词表，也没有步数、时长或花费的硬上限。
- **4 个大脑秒切**：ChatGPT Skydive、阿里云 Qwen-Omni 实时、Gemini Live（实时显示 $100 额度）、局域网 Mac 本地模型（免费）。
- **高危操作 3 秒刹车**：支付、发送、删除这类操作执行前，App 和灵动岛会一起倒数 3 秒；这期间你说任何话或点「取消」都会叫停。
- **只听你说话**：麦克风和模型语音走同一个开启了硬件回声消除的音频引擎。也可以改用本机 TTS，或开启整句缓冲的 Fish Audio。
- **成本透明**：每一轮的 token、延迟、估算费用都记在账本里，可一键导出 JSONL。
- **双通道回环**：优先复用你代理软件里已有的路由，绝不悄悄替换你的 VPN；只有安全时才启动内置隧道。
- **隐私**：API Key 只存本机钥匙串；截图只发给你选择的大脑；诊断日志里没有图片和输入内容。

构建步骤见上方 [Quick start](#quick-start)，安全问题请按 [SECURITY.md](SECURITY.md) 私下报告。
