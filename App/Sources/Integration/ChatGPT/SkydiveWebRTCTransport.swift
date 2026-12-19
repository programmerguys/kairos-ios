// Derived from cell-use / skydive-ios (Examples/CellUseDemo/GlideLive.swift @ ce85dbd4), Apache-2.0.
// Copyright 2026 Raynan Wuyep and cell-use contributors. See Licenses/cell-use-NOTICE.txt.
// Modified for Kairos (2026-12-18 / 2026-12-19):
// - Only the transport is kept (peer connection, mic track, screen track, negotiated DataChannel 0,
//   SDP offer/answer via ChatGPTAccount). Command decoding and receipts live in
//   KairosBrain.ChatGPTSkydiveBrain; touch delivery lives in AgentLoop + DriverPhoneControl.
// - No `timely()` / frame-age / portrait gates: every frame is sent, and a rotated screen just
//   resizes the pixel pool (SkydiveRenderer adapts) without renegotiating or dropping the session.
// - Full RTCPeerConnectionDelegate diagnostics, custom RemoteIO RTCAudioDevice (`SkydiveAudio`)
//   with `AVAudioSession.Mode.default` (no VoIP `.voiceChat` / `VoiceProcessingIO`, eliminating
//   `CoreDeviceError 9022` on `displayservice`), remote audio track enablement, and real-time
//   RemoteIO waveform + RTP stats telemetry.

import AVFoundation
import CoreGraphics
import Foundation
import ImageIO
import KairosBrain
import KairosDriver
@preconcurrency import WebRTC

/// Receives DataChannel 0 messages on WebRTC's signalling thread and forwards them in order.
private final class ChannelEvents: NSObject, RTCDataChannelDelegate, @unchecked Sendable {
    let stream: AsyncStream<Data>
    private let sink: AsyncStream<Data>.Continuation
    let opened: AsyncStream<RTCDataChannelState>
    private let openSink: AsyncStream<RTCDataChannelState>.Continuation
    var onStateChange: (@Sendable (RTCDataChannelState) -> Void)?

    override init() {
        (stream, sink) = AsyncStream.makeStream(of: Data.self, bufferingPolicy: .bufferingOldest(64))
        (opened, openSink) = AsyncStream.makeStream(of: RTCDataChannelState.self, bufferingPolicy: .bufferingNewest(1))
        super.init()
    }

    func dataChannelDidChangeState(_ dataChannel: RTCDataChannel) {
        let state = dataChannel.readyState
        openSink.yield(state)
        onStateChange?(state)
        if state == .closed { finish() }
    }

    func dataChannel(_ dataChannel: RTCDataChannel, didReceiveMessageWith buffer: RTCDataBuffer) {
        if case .dropped = sink.yield(buffer.data) { finish() }
    }

    func finish() {
        sink.finish()
        openSink.finish()
    }
}

/// Observes PeerConnection lifecycle (ICE, DTLS/connection state, remote audio tracks) on WebRTC's thread.
private final class PeerEvents: NSObject, RTCPeerConnectionDelegate, @unchecked Sendable {
    var onICEState: (@Sendable (RTCIceConnectionState) -> Void)?
    var onConnectionState: (@Sendable (RTCPeerConnectionState) -> Void)?
    var onGatheringState: (@Sendable (RTCIceGatheringState) -> Void)?
    var onRemoteAudioTrack: (@Sendable (String) -> Void)?

    func peerConnection(_ peerConnection: RTCPeerConnection, didChange stateChanged: RTCSignalingState) {
        KairosLog.debug(.webrtc, source: "SkydiveWebRTC", "Signaling state -> \(Self.name(stateChanged))")
    }

    func peerConnection(_ peerConnection: RTCPeerConnection, didAdd stream: RTCMediaStream) {
        for track in stream.audioTracks {
            track.isEnabled = true
            onRemoteAudioTrack?(track.trackId)
        }
    }

    func peerConnection(_ peerConnection: RTCPeerConnection, didRemove stream: RTCMediaStream) {}

    func peerConnectionShouldNegotiate(_ peerConnection: RTCPeerConnection) {}

    func peerConnection(_ peerConnection: RTCPeerConnection, didChange newState: RTCIceConnectionState) {
        onICEState?(newState)
    }

    func peerConnection(_ peerConnection: RTCPeerConnection, didChange newState: RTCIceGatheringState) {
        onGatheringState?(newState)
    }

    func peerConnection(_ peerConnection: RTCPeerConnection, didGenerate candidate: RTCIceCandidate) {}

    func peerConnection(_ peerConnection: RTCPeerConnection, didRemove candidates: [RTCIceCandidate]) {}

    func peerConnection(_ peerConnection: RTCPeerConnection, didOpen dataChannel: RTCDataChannel) {
        KairosLog.info(.webrtc, source: "SkydiveWebRTC", "Remote DataChannel opened", metadata: [
            "label": dataChannel.label,
            "id": "\(dataChannel.channelId)"
        ])
    }

    func peerConnection(_ peerConnection: RTCPeerConnection, didChange newState: RTCPeerConnectionState) {
        onConnectionState?(newState)
    }

    func peerConnection(_ peerConnection: RTCPeerConnection, didAdd rtpReceiver: RTCRtpReceiver, streams mediaStreams: [RTCMediaStream]) {
        if let audioTrack = rtpReceiver.track as? RTCAudioTrack {
            audioTrack.isEnabled = true
            onRemoteAudioTrack?(audioTrack.trackId)
        }
    }

    static func name(_ state: RTCSignalingState) -> String {
        switch state {
        case .stable: return "stable"
        case .haveLocalOffer: return "haveLocalOffer"
        case .haveLocalPrAnswer: return "haveLocalPrAnswer"
        case .haveRemoteOffer: return "haveRemoteOffer"
        case .haveRemotePrAnswer: return "haveRemotePrAnswer"
        case .closed: return "closed"
        @unknown default: return "unknown(\(state.rawValue))"
        }
    }

    static func name(_ state: RTCIceConnectionState) -> String {
        switch state {
        case .new: return "new"
        case .checking: return "checking"
        case .connected: return "connected"
        case .completed: return "completed"
        case .failed: return "failed"
        case .disconnected: return "disconnected"
        case .closed: return "closed"
        case .count: return "count"
        @unknown default: return "unknown(\(state.rawValue))"
        }
    }

    static func name(_ state: RTCPeerConnectionState) -> String {
        switch state {
        case .new: return "new"
        case .connecting: return "connecting"
        case .connected: return "connected"
        case .disconnected: return "disconnected"
        case .failed: return "failed"
        case .closed: return "closed"
        @unknown default: return "unknown(\(state.rawValue))"
        }
    }

    static func name(_ state: RTCIceGatheringState) -> String {
        switch state {
        case .new: return "new"
        case .gathering: return "gathering"
        case .complete: return "complete"
        @unknown default: return "unknown(\(state.rawValue))"
        }
    }

    static func name(_ state: RTCDataChannelState) -> String {
        switch state {
        case .connecting: return "connecting"
        case .open: return "open"
        case .closing: return "closing"
        case .closed: return "closed"
        @unknown default: return "unknown(\(state.rawValue))"
        }
    }
}

/// The real ChatGPT Skydive transport: WebRTC (unified plan) with
/// - a custom `kAudioUnitSubType_RemoteIO` `RTCAudioDevice` (`SkydiveAudio`) + `AVAudioSession.Mode.default`
///   so iOS never marks Kairos as a VoIP call (preventing `displayservice` `CoreDeviceError 9022`),
/// - an outgoing microphone track and remote AI voice playback through `SkydiveAudio`,
/// - an outgoing screen track fed from DeviceHub frames / brain observations,
/// - DataChannel 0 (negotiated, ordered) carrying `computer.*` commands and their receipts.
@MainActor
final class SkydiveWebRTCTransport: SkydiveDataChannelTransport {
    private static let sslInitialized: Void = {
        RTCInitializeSSL()
    }()

    enum Failure: Error, LocalizedError {
        case peer, microphone, screen, channel, channelTimeout(iceState: String), notConnected, audioCapture
        var errorDescription: String? {
            switch self {
            case .peer: "WebRTC 无法启动"
            case .microphone: "麦克风音轨不可用"
            case .screen: "屏幕视频轨不可用"
            case .channel: "无法创建 Skydive 指令通道"
            case .channelTimeout(let iceState): "Skydive 指令通道未能打开（ICE: \(iceState)），请检查代理 UDP/WebRTC 转发"
            case .notConnected: "Skydive 尚未连接"
            case .audioCapture: "RemoteIO 音频采集启动失败"
            }
        }
    }

    /// Target horizontal resolution for WebRTC screen streaming (keeps even width/height).
    static let targetVideoWidth = 720

    nonisolated let incomingMessages: AsyncStream<Data>
    private let incomingSink: AsyncStream<Data>.Continuation
    private let account: ChatGPTAccount
    private var audioDevice: SkydiveAudio?
    private var callFactory: RTCPeerConnectionFactory?
    private var peer: RTCPeerConnection?
    private var peerEvents: PeerEvents?
    private var channel: RTCDataChannel?
    private var events: ChannelEvents?
    private var forward: Task<Void, Never>?
    private var statsTask: Task<Void, Never>?
    private var microphone: RTCAudioTrack?
    private var microphoneRequestedEnabled = true
    private var source: RTCVideoSource?
    private var capturer: RTCVideoCapturer?
    private var renderer: SkydiveRenderer?
    private var viewport = (width: 720, height: 1560)
    private var sending = false
    private var isAudioSessionActive = false
    private var audioRecovery = AudioSessionRecoveryPolicy()
    private var audioObservers: [NSObjectProtocol] = []

    // Telemetry counters
    private var pushedFramesSinceLastLog = 0
    private var totalPushedFrames = 0
    private var lastVideoLogAt = Date.distantPast
    private var lastStatsLogAt = Date.distantPast
    private var connectedAt: Date?
    private var loggedFirstAudioTx = false
    private var loggedFirstAudioRx = false
    private var warnedNoAudioTx = false

    /// Real-time microphone energy in [0, 1] extracted from WebRTC's own `media-source` audio stats.
    var onAudioLevel: (@MainActor (Float) -> Void)?
    /// Called when ICE / PeerConnection fails or DataChannel closes unexpectedly after connecting.
    var onStateError: (@MainActor (String) -> Void)?

    init(account: ChatGPTAccount) {
        self.account = account
        (incomingMessages, incomingSink) = AsyncStream.makeStream(of: Data.self, bufferingPolicy: .bufferingOldest(64))
    }

    var isChannelOpen: Bool { channel?.readyState == .open }

    // MARK: Session

    /// `token` is ignored: `ChatGPTAccount.answer` carries (and refreshes) the OAuth session.
    func connect(token: String, viewportWidth: Int, viewportHeight: Int) async throws {
        if peer != nil || channel != nil || sending || isAudioSessionActive || audioDevice != nil {
            teardownSynchronously()
        }
        viewport = SkydiveRenderer.scaledToWidth(
            sourceWidth: max(2, viewportWidth),
            sourceHeight: max(2, viewportHeight),
            targetWidth: Self.targetVideoWidth
        )
        renderer = SkydiveRenderer(targetWidth: Self.targetVideoWidth, height: viewport.height)
        KairosLog.info(.webrtc, source: "SkydiveWebRTC", "Starting WebRTC connect (RemoteIO + Mode.default)", metadata: [
            "viewport": "\(viewport.width)x\(viewport.height)"
        ])

        activateSystemAudioSession()

        let config = RTCConfiguration()
        config.sdpSemantics = .unifiedPlan
        _ = Self.sslInitialized
        let io = SkydiveAudio()
        audioDevice = io
        let factory = RTCPeerConnectionFactory(
            encoderFactory: RTCDefaultVideoEncoderFactory(),
            decoderFactory: RTCDefaultVideoDecoderFactory(),
            audioDevice: io
        )
        callFactory = factory
        let constraints = RTCMediaConstraints(mandatoryConstraints: nil, optionalConstraints: nil)

        let pcDelegate = PeerEvents()
        pcDelegate.onICEState = { [weak self] state in
            let name = PeerEvents.name(state)
            KairosLog.info(.webrtc, source: "SkydiveWebRTC", "ICE state -> \(name)")
            if state == .failed || state == .closed {
                Task { @MainActor [weak self] in
                    guard let self, self.sending else { return }
                    KairosLog.error(.webrtc, source: "SkydiveWebRTC", "ICE failed/closed during active session: \(name)")
                    self.onStateError?("WebRTC ICE 连接中断（\(name)）")
                }
            }
        }
        pcDelegate.onConnectionState = { [weak self] state in
            let name = PeerEvents.name(state)
            KairosLog.info(.webrtc, source: "SkydiveWebRTC", "PeerConnection state -> \(name)")
            if state == .failed {
                Task { @MainActor [weak self] in
                    guard let self, self.sending else { return }
                    KairosLog.error(.webrtc, source: "SkydiveWebRTC", "PeerConnection failed")
                    self.onStateError?("WebRTC 连接失败，请检查代理或网络")
                }
            }
        }
        pcDelegate.onGatheringState = { state in
            KairosLog.debug(.webrtc, source: "SkydiveWebRTC", "ICE gathering -> \(PeerEvents.name(state))")
        }
        pcDelegate.onRemoteAudioTrack = { trackID in
            KairosLog.info(.audio, source: "SkydiveWebRTC", "Remote audio track attached & enabled", metadata: ["trackId": trackID])
        }
        peerEvents = pcDelegate

        guard let pc = factory.peerConnection(with: config, constraints: constraints, delegate: pcDelegate) else {
            KairosLog.error(.webrtc, source: "SkydiveWebRTC", "Failed to create RTCPeerConnection")
            throw Failure.peer
        }
        peer = pc

        let audioConstraints = RTCMediaConstraints(
            mandatoryConstraints: nil,
            optionalConstraints: [
                "googEchoCancellation": "true",
                "googAutoGainControl": "true",
                "googNoiseSuppression": "true",
                "googHighpassFilter": "true"
            ]
        )
        let audioSource = factory.audioSource(with: audioConstraints)
        let mic = factory.audioTrack(with: audioSource, trackId: "mic")
        mic.isEnabled = false
        microphone = mic
        guard pc.add(mic, streamIds: ["kairos"]) != nil else {
            KairosLog.error(.audio, source: "SkydiveWebRTC", "Failed to attach microphone track")
            throw Failure.microphone
        }

        let video = factory.videoSource(forScreenCast: true)
        source = video
        capturer = RTCVideoCapturer(delegate: video)
        let track = factory.videoTrack(with: video, trackId: "screen")
        let send = RTCRtpTransceiverInit()
        send.direction = .sendOnly
        guard let screen = pc.addTransceiver(with: track, init: send) else {
            KairosLog.error(.webrtc, source: "SkydiveWebRTC", "Failed to add screen transceiver")
            throw Failure.screen
        }

        let dc = RTCDataChannelConfiguration()
        dc.isNegotiated = true; dc.channelId = 0; dc.isOrdered = true
        guard let data = pc.dataChannel(forLabel: "", configuration: dc) else {
            KairosLog.error(.webrtc, source: "SkydiveWebRTC", "Failed to create DataChannel 0")
            throw Failure.channel
        }
        let listener = ChannelEvents()
        listener.onStateChange = { [weak self] state in
            let name = PeerEvents.name(state)
            KairosLog.info(.webrtc, source: "SkydiveWebRTC", "DataChannel 0 state -> \(name)")
            if state == .closed {
                Task { @MainActor [weak self] in
                    guard let self, self.sending else { return }
                    self.onStateError?("Skydive 指令通道已关闭")
                }
            }
        }
        events = listener; channel = data; data.delegate = listener

        let offer = try await pc.offer(for: constraints)
        try Task.checkCancellation()
        try await pc.setLocalDescription(offer)
        KairosLog.debug(.webrtc, source: "SkydiveWebRTC", "Local SDP offer set, gathering ICE candidates")
        for _ in 0..<60 where pc.iceGatheringState != .complete {
            try await Task.sleep(for: .milliseconds(50))
        }
        try Task.checkCancellation()
        let offerSDP = pc.localDescription?.sdp ?? offer.sdp
        let answer = try await account.answer(offerSDP, width: viewport.width, height: viewport.height)
        try Task.checkCancellation()
        try await pc.setRemoteDescription(RTCSessionDescription(type: .answer, sdp: answer))
        KairosLog.info(.webrtc, source: "SkydiveWebRTC", "Remote SDP answer applied, waiting for DataChannel 0 open")

        for _ in 0..<150 where data.readyState != .open {
            if pc.iceConnectionState == .failed || pc.connectionState == .failed {
                break
            }
            try await Task.sleep(for: .milliseconds(100))
        }
        try Task.checkCancellation()
        guard data.readyState == .open else {
            let iceName = PeerEvents.name(pc.iceConnectionState)
            KairosLog.error(.webrtc, source: "SkydiveWebRTC", "DataChannel 0 failed to open", metadata: [
                "dcState": PeerEvents.name(data.readyState),
                "iceState": iceName,
                "pcState": PeerEvents.name(pc.connectionState)
            ])
            await disconnect()
            throw Failure.channelTimeout(iceState: iceName)
        }

        // Ensure all remote audio tracks are enabled for speaker playback.
        for receiver in pc.receivers {
            if let audioTrack = receiver.track as? RTCAudioTrack {
                audioTrack.isEnabled = true
                KairosLog.info(.audio, source: "SkydiveWebRTC", "Verified remote audio receiver enabled", metadata: ["trackId": audioTrack.trackId])
            }
        }

        // Text on screen matters more than motion: keep resolution, drop frame rate under load.
        let parameters = screen.sender.parameters
        parameters.degradationPreference = NSNumber(value: RTCDegradationPreference.maintainResolution.rawValue)
        screen.sender.parameters = parameters

        let sink = incomingSink
        forward = Task { for await message in listener.stream { sink.yield(message) } }

        // Explicitly start RemoteIO capture & playback under AVAudioSession.Mode.default.
        installAudioSessionObserversIfNeeded()
        activateSystemAudioSession()
        mic.isEnabled = microphoneRequestedEnabled
        let captureStarted = io.startCapture()
        if !captureStarted {
            KairosLog.error(.audio, source: "SkydiveWebRTC", "RemoteIO startCapture failed", metadata: [
                "status": "\(io.lastStatus)",
                "route": currentAudioRouteSummary()
            ])
        }
        sending = true
        audioRecovery.setSending(true)
        audioRecovery.resume()
        connectedAt = Date()
        loggedFirstAudioTx = false
        loggedFirstAudioRx = false
        warnedNoAudioTx = false
        totalPushedFrames = 0
        pushedFramesSinceLastLog = 0
        lastVideoLogAt = Date()
        lastStatsLogAt = Date()

        KairosLog.info(.webrtc, source: "SkydiveWebRTC", "Skydive WebRTC fully connected (RemoteIO)", metadata: [
            "micEnabled": "\(mic.isEnabled)",
            "remoteIOStarted": "\(captureStarted)",
            "iceState": PeerEvents.name(pc.iceConnectionState),
            "route": currentAudioRouteSummary()
        ])
        startStatsPolling(pc)
    }

    func disconnect() async {
        teardownSynchronously()
    }

    /// Synchronous teardown safe to call from `applicationWillTerminate` or `disconnect()`:
    /// stops RemoteIO, closes the peer/channel, and notifies iOS to hand the microphone back
    /// immediately to other apps (e.g. WeChat IME voice input).
    func teardownSynchronously() {
        sending = false
        audioRecovery.setSending(false)
        removeAudioSessionObservers()
        statsTask?.cancel(); statsTask = nil
        forward?.cancel(); forward = nil
        events?.onStateChange = nil
        events?.finish(); events = nil
        channel?.delegate = nil; channel?.close(); channel = nil
        microphone?.isEnabled = false; microphone = nil
        audioDevice?.stopCapture()
        peer?.delegate = nil; peer?.close(); peer = nil
        peerEvents = nil
        callFactory = nil
        audioDevice = nil
        source = nil; capturer = nil; renderer = nil
        connectedAt = nil
        onAudioLevel?(0)
        deactivateSystemAudioSession()
    }

    /// Temporarily stops RemoteIO and releases `AVAudioSession` (e.g. when the user pauses a session)
    /// so other apps (e.g. WeChat IME voice input) regain the microphone immediately.
    func suspendAudioSession() {
        audioRecovery.suspend()
        microphone?.isEnabled = false
        audioDevice?.stopCapture()
        onAudioLevel?(0)
        deactivateSystemAudioSession()
    }

    /// Re-activates `AVAudioSession` (`.default` mode) and restarts RemoteIO when resuming a paused session.
    func resumeAudioSession() {
        audioRecovery.resume()
        guard sending else { return }
        activateSystemAudioSession()
        let started = audioDevice?.startCapture() ?? false
        microphone?.isEnabled = microphoneRequestedEnabled
        KairosLog.info(.audio, source: "SkydiveWebRTC", "Resumed RemoteIO audio session", metadata: [
            "remoteIOStarted": "\(started)",
            "route": currentAudioRouteSummary()
        ])
    }

    /// Called after DeviceHub finishes an on-demand `displayservice` HID-auth burst.
    /// If iOS interrupted our audio session during the burst without delivering `.ended`,
    /// re-activates `AVAudioSession` and restarts RemoteIO cleanly.
    func notifyHIDBurstCompleted() {
        if case .recover(let reason) = audioRecovery.handlePostHIDBurstCheck() {
            recoverAudioSession(reason: reason)
        }
    }

    private func deactivateSystemAudioSession() {
        guard isAudioSessionActive else { return }
        #if os(iOS)
        let session = AVAudioSession.sharedInstance()
        try? session.setPreferredInput(nil)
        try? session.setActive(false, options: [.notifyOthersOnDeactivation])
        #endif
        isAudioSessionActive = false
        KairosLog.info(.audio, source: "SkydiveWebRTC", "AVAudioSession deactivated (notifyOthersOnDeactivation)")
    }

    /// Called ONLY on app termination (`applicationWillTerminate`) or full session stop
    /// after `teardownSynchronously()`, ensuring other apps (e.g. WeChat IME voice input)
    /// regain the microphone immediately without ever touching `RTCAudioSession`.
    static func releaseSystemAudioSessionOnExit() {
        #if os(iOS)
        let session = AVAudioSession.sharedInstance()
        try? session.setPreferredInput(nil)
        try? session.setActive(false, options: [.notifyOthersOnDeactivation])
        #endif
    }

    // MARK: Outgoing

    func sendDataChannelMessage(_ data: Data) async throws {
        guard let channel, channel.readyState == .open else { throw Failure.notConnected }
        if let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let type = obj["type"] as? String {
            KairosLog.debug(.webrtc, source: "SkydiveWebRTC", "DC send -> \(type)", metadata: ["bytes": "\(data.count)"])
        }
        guard channel.sendData(RTCDataBuffer(data: data, isBinary: false)) else { throw Failure.notConnected }
    }

    /// Observation frames from the brain (JPEG). Decoded and pushed like a live frame.
    func sendVideoFrame(_ frame: LiveScreenFrame) async throws {
        guard sending else { throw Failure.notConnected }
        guard let source = CGImageSourceCreateWithData(frame.jpegData as CFData, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { return }
        await pushScreen(image, at: frame.capturedAt)
    }

    /// Live frames straight from DeviceHub (no JPEG round trip). Safe to call at frame rate.
    func pushScreen(_ image: CGImage, at time: Date = Date()) async {
        guard sending, let renderer, let source, let capturer else { return }
        guard let prepared = await renderer.prepare(image, time: time, compareWith: nil), sending else { return }
        let frame = RTCVideoFrame(buffer: RTCCVPixelBuffer(pixelBuffer: prepared.buffer), rotation: ._0,
                                  timeStampNs: Int64(ProcessInfo.processInfo.systemUptime * 1e9))
        source.capturer(capturer, didCapture: frame)

        totalPushedFrames += 1
        pushedFramesSinceLastLog += 1
        let now = Date()
        if totalPushedFrames == 1 {
            KairosLog.info(.webrtc, source: "SkydiveWebRTC", "First screen frame pushed", metadata: [
                "resolution": "\(prepared.width)x\(prepared.height)"
            ])
            lastVideoLogAt = now
        } else if now.timeIntervalSince(lastVideoLogAt) >= 5.0 {
            let fps = Double(pushedFramesSinceLastLog) / now.timeIntervalSince(lastVideoLogAt)
            KairosLog.debug(.webrtc, source: "SkydiveWebRTC", "Screen video stream active", metadata: [
                "fps": String(format: "%.1f", fps),
                "resolution": "\(prepared.width)x\(prepared.height)",
                "totalFrames": "\(totalPushedFrames)"
            ])
            pushedFramesSinceLastLog = 0
            lastVideoLogAt = now
        }
    }

    /// The mic reaches Skydive through WebRTC's own capture (`microphone` track), which applies
    /// echo cancellation against the model's voice; Kairos' PCM tap is not re-sent here.
    func sendAudioPCM16(_ pcmData: Data, sampleRate: Int) async throws {}

    func updateVideoDimensions(width: Int, height: Int) async {
        guard width > 1, height > 1 else { return }
        let scaled = SkydiveRenderer.scaledToWidth(sourceWidth: width, sourceHeight: height, targetWidth: Self.targetVideoWidth)
        guard scaled != viewport else { return }
        viewport = scaled
        KairosLog.info(.webrtc, source: "SkydiveWebRTC", "Video viewport resized", metadata: [
            "viewport": "\(scaled.width)x\(scaled.height)"
        ])
        await renderer?.resize(width: scaled.width, height: scaled.height)
    }

    /// Mutes the outgoing microphone (UI mute) without tearing the session down.
    func setMicrophoneEnabled(_ enabled: Bool) {
        microphoneRequestedEnabled = enabled
        microphone?.isEnabled = enabled && sending
        if !enabled { onAudioLevel?(0) }
        KairosLog.info(.audio, source: "SkydiveWebRTC", enabled ? "Microphone unmuted" : "Microphone muted")
    }

    // MARK: - Private Audio & Stats Helpers

    private func installAudioSessionObserversIfNeeded() {
        #if os(iOS)
        guard audioObservers.isEmpty else { return }
        let center = NotificationCenter.default
        let interruption = center.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: AVAudioSession.sharedInstance(),
            queue: .main
        ) { [weak self] note in
            let rawType = (note.userInfo?[AVAudioSessionInterruptionTypeKey] as? NSNumber)?.uintValue
            let rawOptions = (note.userInfo?[AVAudioSessionInterruptionOptionKey] as? NSNumber)?.uintValue ?? 0
            Task { @MainActor [weak self] in
                guard let self else { return }
                let type = rawType.flatMap(AVAudioSession.InterruptionType.init(rawValue:))
                switch type {
                case .began:
                    self.audioRecovery.handleInterruptionBegan()
                    KairosLog.warn(.audio, source: "SkydiveWebRTC", "AVAudioSession interruption began", metadata: [
                        "route": self.currentAudioRouteSummary()
                    ])
                case .ended:
                    let shouldResume = AVAudioSession.InterruptionOptions(rawValue: rawOptions).contains(.shouldResume)
                    KairosLog.info(.audio, source: "SkydiveWebRTC", "AVAudioSession interruption ended", metadata: [
                        "shouldResume": "\(shouldResume)",
                        "route": self.currentAudioRouteSummary()
                    ])
                    if case .recover(let reason) = self.audioRecovery.handleInterruptionEnded() {
                        self.recoverAudioSession(reason: reason)
                    }
                case nil:
                    break
                @unknown default:
                    break
                }
            }
        }
        let routeChange = center.addObserver(
            forName: AVAudioSession.routeChangeNotification,
            object: AVAudioSession.sharedInstance(),
            queue: .main
        ) { [weak self] note in
            let rawReason = (note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? NSNumber)?.uintValue ?? 0
            Task { @MainActor [weak self] in
                guard let self, self.sending else { return }
                KairosLog.debug(.audio, source: "SkydiveWebRTC", "AVAudioSession route changed", metadata: [
                    "reason": "\(rawReason)",
                    "route": self.currentAudioRouteSummary()
                ])
            }
        }
        let mediaReset = center.addObserver(
            forName: AVAudioSession.mediaServicesWereResetNotification,
            object: AVAudioSession.sharedInstance(),
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                KairosLog.warn(.audio, source: "SkydiveWebRTC", "AVAudioSession media services reset")
                if case .recover(let reason) = self.audioRecovery.handleMediaServicesReset() {
                    self.recoverAudioSession(reason: reason)
                }
            }
        }
        audioObservers = [interruption, routeChange, mediaReset]
        #endif
    }

    private func removeAudioSessionObservers() {
        for observer in audioObservers {
            NotificationCenter.default.removeObserver(observer)
        }
        audioObservers.removeAll()
    }

    private func recoverAudioSession(reason: String) {
        guard sending else { return }
        KairosLog.info(.audio, source: "SkydiveWebRTC", "Recovering RemoteIO audio session", metadata: ["reason": reason])
        audioDevice?.stopCapture()
        deactivateSystemAudioSession()
        activateSystemAudioSession()
        let started = audioDevice?.startCapture() ?? false
        microphone?.isEnabled = microphoneRequestedEnabled
        KairosLog.info(.audio, source: "SkydiveWebRTC", "RemoteIO recovery finished", metadata: [
            "reason": reason,
            "remoteIOStarted": "\(started)",
            "route": currentAudioRouteSummary()
        ])
    }

    private func activateSystemAudioSession() {
        #if os(iOS)
        do {
            let audio = AVAudioSession.sharedInstance()
            try audio.setCategory(
                .playAndRecord,
                mode: .default,
                options: [.defaultToSpeaker, .allowBluetoothHFP, .mixWithOthers]
            )
            try? audio.setPreferredSampleRate(48_000)
            try? audio.setPreferredIOBufferDuration(0.01)
            try? audio.setAllowHapticsAndSystemSoundsDuringRecording(true)
            try audio.setActive(true)
            isAudioSessionActive = true
            KairosLog.info(.audio, source: "SkydiveWebRTC", "AVAudioSession configured (playAndRecord + Mode.default)", metadata: [
                "mode": audio.mode.rawValue,
                "sampleRate": "\(Int(audio.sampleRate))",
                "route": currentAudioRouteSummary()
            ])
        } catch {
            KairosLog.error(.audio, source: "SkydiveWebRTC", "AVAudioSession error: \(error.localizedDescription)")
        }
        #else
        isAudioSessionActive = true
        #endif
    }

    /// Extracts a normalized [0, 1] perceptual level from `SkydiveAudio.waveformSnapshot`.
    /// Lower 20 bits pack five 4-bit RMS buckets (0...8), newest in bits 0...3.
    static func normalizedLevel(fromWaveformSnapshot snapshot: UInt64) -> Float {
        let newest = Float(snapshot & 0xF) / 8.0
        let previous = Float((snapshot >> 4) & 0xF) / 8.0
        return min(1.0, max(newest, previous * 0.7))
    }

    private func currentAudioRouteSummary() -> String {
        #if os(iOS)
        let route = AVAudioSession.sharedInstance().currentRoute
        let inputs = route.inputs.map { $0.portType.rawValue }.joined(separator: ",")
        let outputs = route.outputs.map { $0.portType.rawValue }.joined(separator: ",")
        return "in=[\(inputs)] out=[\(outputs)]"
        #else
        return "macOS"
        #endif
    }

    private func startStatsPolling(_ pc: RTCPeerConnection) {
        statsTask?.cancel()
        statsTask = Task { [weak self, weak pc] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(120))
                guard let self, let pc, self.sending else { return }
                let report = await withCheckedContinuation { continuation in
                    pc.statistics { statsReport in
                        continuation.resume(returning: statsReport)
                    }
                }
                guard !Task.isCancelled, self.sending else { return }
                self.processStats(report)
            }
        }
    }

    private func processStats(_ report: RTCStatisticsReport) {
        var rawMicLevel: Double = 0
        var audioTxBytes: Int64 = 0
        var audioRxBytes: Int64 = 0
        var videoTxFrames: Int64 = 0

        for stat in report.statistics.values {
            let kind = stat.values["kind"] as? String ?? stat.values["mediaType"] as? String
            switch stat.type {
            case "media-source" where kind == "audio":
                if let level = (stat.values["audioLevel"] as? NSNumber)?.doubleValue {
                    rawMicLevel = max(rawMicLevel, level)
                }
            case "outbound-rtp" where kind == "audio":
                if let bytes = (stat.values["bytesSent"] as? NSNumber)?.int64Value {
                    audioTxBytes += bytes
                }
            case "inbound-rtp" where kind == "audio":
                if let bytes = (stat.values["bytesReceived"] as? NSNumber)?.int64Value {
                    audioRxBytes += bytes
                }
            case "outbound-rtp" where kind == "video":
                if let frames = (stat.values["framesSent"] as? NSNumber)?.int64Value {
                    videoTxFrames += frames
                }
            default:
                break
            }
        }

        // Combine RemoteIO's real hardware PCM waveform level with WebRTC's media-source stat
        // so the main-screen micro-waveform always reacts immediately to live microphone input.
        let remoteIOLevel = audioDevice.map { Self.normalizedLevel(fromWaveformSnapshot: $0.waveformSnapshot) } ?? 0
        let statsLevel = min(1, Float(sqrt(max(0, rawMicLevel)) * 1.45))
        let level: Float = microphoneRequestedEnabled ? max(remoteIOLevel, statsLevel) : 0
        onAudioLevel?(level)

        if audioTxBytes > 0 && !loggedFirstAudioTx {
            loggedFirstAudioTx = true
            KairosLog.info(.audio, source: "SkydiveWebRTC", "Audio uplink confirmed (mic RTP flowing)", metadata: [
                "txBytes": "\(audioTxBytes)",
                "remoteIOIn": "\(audioDevice?.inputFrames ?? 0)",
                "remoteIODelivered": "\(audioDevice?.deliveredFrames ?? 0)"
            ])
        }
        if audioRxBytes > 0 && !loggedFirstAudioRx {
            loggedFirstAudioRx = true
            KairosLog.info(.audio, source: "SkydiveWebRTC", "Remote audio downlink confirmed (AI voice RTP flowing)", metadata: [
                "rxBytes": "\(audioRxBytes)"
            ])
        }

        let now = Date()
        if !warnedNoAudioTx, microphoneRequestedEnabled, audioTxBytes == 0,
           let connectedAt, now.timeIntervalSince(connectedAt) >= 4.0 {
            warnedNoAudioTx = true
            KairosLog.warn(.audio, source: "SkydiveWebRTC", "No mic audio bytes sent 4s after connect", metadata: [
                "route": currentAudioRouteSummary(),
                "remoteIOIn": "\(audioDevice?.inputFrames ?? 0)",
                "remoteIODelivered": "\(audioDevice?.deliveredFrames ?? 0)",
                "remoteIOHasSignal": "\(audioDevice?.hasSignal ?? false)",
                "remoteIOStatus": "\(audioDevice?.lastStatus ?? 0)"
            ])
        }

        if now.timeIntervalSince(lastStatsLogAt) >= 5.0 {
            lastStatsLogAt = now
            KairosLog.debug(.webrtc, source: "SkydiveWebRTC", "RTP telemetry", metadata: [
                "audioTxBytes": "\(audioTxBytes)",
                "audioRxBytes": "\(audioRxBytes)",
                "videoTxFrames": "\(videoTxFrames)",
                "remoteIOIn": "\(audioDevice?.inputFrames ?? 0)",
                "remoteIODelivered": "\(audioDevice?.deliveredFrames ?? 0)",
                "micLevel": String(format: "%.2f", level)
            ])
        }
    }
}
