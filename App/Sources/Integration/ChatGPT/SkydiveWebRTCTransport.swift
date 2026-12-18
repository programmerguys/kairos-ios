// Derived from cell-use / skydive-ios (Examples/CellUseDemo/GlideLive.swift @ ce85dbd4), Apache-2.0.
// Copyright 2026 Raynan Wuyep and cell-use contributors. See Licenses/cell-use-NOTICE.txt.
// Modified for Kairos (2026-12-18):
// - Only the transport is kept (peer connection, mic track, screen track, negotiated DataChannel 0,
//   SDP offer/answer via ChatGPTAccount). Command decoding and receipts live in
//   KairosBrain.ChatGPTSkydiveBrain; touch delivery lives in AgentLoop + DriverPhoneControl.
// - No `timely()` / frame-age / portrait gates: every frame is sent, and a rotated screen just
//   resizes the pixel pool (SkydiveRenderer adapts) without renegotiating or dropping the session.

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

    override init() {
        (stream, sink) = AsyncStream.makeStream(of: Data.self, bufferingPolicy: .bufferingOldest(64))
        (opened, openSink) = AsyncStream.makeStream(of: RTCDataChannelState.self, bufferingPolicy: .bufferingNewest(1))
        super.init()
    }
    func dataChannelDidChangeState(_ dataChannel: RTCDataChannel) {
        openSink.yield(dataChannel.readyState)
        if dataChannel.readyState == .closed { finish() }
    }
    func dataChannel(_ dataChannel: RTCDataChannel, didReceiveMessageWith buffer: RTCDataBuffer) {
        if case .dropped = sink.yield(buffer.data) { finish() }
    }
    func finish() { sink.finish(); openSink.finish() }
}

/// The real ChatGPT Skydive transport: WebRTC (unified plan) with
/// - an outgoing microphone track (WebRTC's own audio unit captures the mic; the model's voice
///   plays through WebRTC's remote audio track),
/// - an outgoing screen track fed from DeviceHub frames / brain observations,
/// - DataChannel 0 (negotiated, ordered) carrying `computer.*` commands and their receipts.
@MainActor
final class SkydiveWebRTCTransport: SkydiveDataChannelTransport {
    private static let factory: RTCPeerConnectionFactory = {
        RTCInitializeSSL()
        return RTCPeerConnectionFactory(encoderFactory: RTCDefaultVideoEncoderFactory(),
                                        decoderFactory: RTCDefaultVideoDecoderFactory())
    }()

    enum Failure: Error, LocalizedError {
        case peer, microphone, screen, channel, channelTimeout, notConnected
        var errorDescription: String? {
            switch self {
            case .peer: "WebRTC 无法启动"
            case .microphone: "麦克风音轨不可用"
            case .screen: "屏幕视频轨不可用"
            case .channel: "无法创建 Skydive 指令通道"
            case .channelTimeout: "Skydive 指令通道未能打开"
            case .notConnected: "Skydive 尚未连接"
            }
        }
    }

    /// Target horizontal resolution for WebRTC screen streaming (keeps even width/height).
    static let targetVideoWidth = 720

    nonisolated let incomingMessages: AsyncStream<Data>
    private let incomingSink: AsyncStream<Data>.Continuation
    private let account: ChatGPTAccount
    private var peer: RTCPeerConnection?
    private var channel: RTCDataChannel?
    private var events: ChannelEvents?
    private var forward: Task<Void, Never>?
    private var microphone: RTCAudioTrack?
    private var microphoneRequestedEnabled = true
    private var source: RTCVideoSource?
    private var capturer: RTCVideoCapturer?
    private var renderer: SkydiveRenderer?
    private var viewport = (width: 720, height: 1560)
    private var sending = false

    init(account: ChatGPTAccount) {
        self.account = account
        (incomingMessages, incomingSink) = AsyncStream.makeStream(of: Data.self, bufferingPolicy: .bufferingOldest(64))
    }

    var isChannelOpen: Bool { channel?.readyState == .open }

    // MARK: Session

    /// `token` is ignored: `ChatGPTAccount.answer` carries (and refreshes) the OAuth session.
    func connect(token: String, viewportWidth: Int, viewportHeight: Int) async throws {
        await disconnect()
        viewport = SkydiveRenderer.scaledToWidth(
            sourceWidth: max(2, viewportWidth),
            sourceHeight: max(2, viewportHeight),
            targetWidth: Self.targetVideoWidth
        )
        renderer = SkydiveRenderer(targetWidth: Self.targetVideoWidth, height: viewport.height)

        let rtcAudio = RTCAudioSession.sharedInstance()
        rtcAudio.useManualAudio = true
        rtcAudio.isAudioEnabled = false
        let rtcConfig = RTCAudioSessionConfiguration.webRTC()
        rtcConfig.categoryOptions.formUnion([.mixWithOthers, .defaultToSpeaker])
        RTCAudioSessionConfiguration.setWebRTC(rtcConfig)

        let config = RTCConfiguration()
        config.sdpSemantics = .unifiedPlan
        let factory = Self.factory
        let constraints = RTCMediaConstraints(mandatoryConstraints: nil, optionalConstraints: nil)
        guard let pc = factory.peerConnection(with: config, constraints: constraints, delegate: nil) else { throw Failure.peer }
        peer = pc

        let mic = factory.audioTrack(withTrackId: "mic")
        mic.isEnabled = false
        microphone = mic
        guard pc.add(mic, streamIds: ["kairos"]) != nil else { throw Failure.microphone }

        let video = factory.videoSource(forScreenCast: true)
        source = video
        capturer = RTCVideoCapturer(delegate: video)
        let track = factory.videoTrack(with: video, trackId: "screen")
        let send = RTCRtpTransceiverInit()
        send.direction = .sendOnly
        guard let screen = pc.addTransceiver(with: track, init: send) else { throw Failure.screen }

        let dc = RTCDataChannelConfiguration()
        dc.isNegotiated = true; dc.channelId = 0; dc.isOrdered = true
        guard let data = pc.dataChannel(forLabel: "", configuration: dc) else { throw Failure.channel }
        let listener = ChannelEvents()
        events = listener; channel = data; data.delegate = listener

        let offer = try await pc.offer(for: constraints)
        try Task.checkCancellation()
        try await pc.setLocalDescription(offer)
        for _ in 0..<60 where pc.iceGatheringState != .complete { try await Task.sleep(for: .milliseconds(50)) }
        try Task.checkCancellation()
        let answer = try await account.answer(pc.localDescription?.sdp ?? offer.sdp,
                                              width: viewport.width, height: viewport.height)
        try Task.checkCancellation()
        try await pc.setRemoteDescription(RTCSessionDescription(type: .answer, sdp: answer))
        for _ in 0..<150 where data.readyState != .open { try await Task.sleep(for: .milliseconds(100)) }
        try Task.checkCancellation()
        guard data.readyState == .open else { await disconnect(); throw Failure.channelTimeout }

        // Text on screen matters more than motion: keep resolution, drop frame rate under load.
        let parameters = screen.sender.parameters
        parameters.degradationPreference = NSNumber(value: RTCDegradationPreference.maintainResolution.rawValue)
        screen.sender.parameters = parameters

        let sink = incomingSink
        forward = Task { for await message in listener.stream { sink.yield(message) } }
        rtcAudio.isAudioEnabled = true
        mic.isEnabled = microphoneRequestedEnabled
        sending = true
    }

    func disconnect() async {
        sending = false
        forward?.cancel(); forward = nil
        events?.finish(); events = nil
        channel?.delegate = nil; channel?.close(); channel = nil
        microphone?.isEnabled = false; microphone = nil
        peer?.close(); peer = nil
        source = nil; capturer = nil; renderer = nil
        RTCAudioSession.sharedInstance().isAudioEnabled = false
    }

    // MARK: Outgoing

    func sendDataChannelMessage(_ data: Data) async throws {
        guard let channel, channel.readyState == .open else { throw Failure.notConnected }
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
    }

    /// The mic reaches Skydive through WebRTC's own capture (`microphone` track), which applies
    /// echo cancellation against the model's voice; Kairos' PCM tap is not re-sent here.
    func sendAudioPCM16(_ pcmData: Data, sampleRate: Int) async throws {}

    func updateVideoDimensions(width: Int, height: Int) async {
        guard width > 1, height > 1 else { return }
        let scaled = SkydiveRenderer.scaledToWidth(sourceWidth: width, sourceHeight: height, targetWidth: Self.targetVideoWidth)
        guard scaled != viewport else { return }
        viewport = scaled
        await renderer?.resize(width: scaled.width, height: scaled.height)
    }

    /// Mutes the outgoing microphone (UI mute) without tearing the session down.
    func setMicrophoneEnabled(_ enabled: Bool) {
        microphoneRequestedEnabled = enabled
        microphone?.isEnabled = enabled && sending
    }
}
