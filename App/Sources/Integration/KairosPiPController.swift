import AVFoundation
import AVKit
import CoreGraphics
import CoreMedia
import Foundation
import KairosBrain
import KairosDriver
import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

/// Manages the cross-app Picture-in-Picture floating annotation window using
/// `AVPictureInPictureController` + `AVSampleBufferDisplayLayer`.
///
/// - Never activates or modifies `AVAudioSession` (relies on the app's existing `audio`
///   background mode so it never collides with WebRTC RemoteIO or triggers 9022).
/// - Maintains a low-power 1fps keepalive while a session is active so iOS keeps the PiP
///   surface alive across third-party apps.
/// - Cleanly tears down on session stop or `applicationWillTerminate`.
@MainActor
final class KairosPiPController: NSObject {
    private let renderer = KairosPiPAnnotationRenderer(width: 720, height: 280)
    #if os(iOS)
    let displayLayer: AVSampleBufferDisplayLayer
    private var pipController: AVPictureInPictureController?
    #endif

    private var keepaliveTask: Task<Void, Never>?
    private var isSessionActive = false
    private var isEnabled = true
    private var currentState = PiPAnnotationState(
        statusBadge: "Kairos",
        text: "等待模型指令与标注..."
    )
    private var currentScreenshot: CGImage?
    private(set) var isPictureInPictureActive = false

    override init() {
        #if os(iOS)
        let layer = AVSampleBufferDisplayLayer()
        layer.videoGravity = .resizeAspect
        layer.backgroundColor = UIColor(red: 247/255, green: 247/255, blue: 249/255, alpha: 1).cgColor
        self.displayLayer = layer
        #endif
        super.init()
        #if os(iOS)
        configurePiPControllerIfSupported()
        #endif
    }

    #if os(iOS)
    private func configurePiPControllerIfSupported() {
        guard AVPictureInPictureController.isPictureInPictureSupported() else {
            KairosLog.info(.loop, source: "PiP", "Picture-in-Picture not supported on this device")
            return
        }
        let source = AVPictureInPictureController.ContentSource(
            sampleBufferDisplayLayer: displayLayer,
            playbackDelegate: self
        )
        let controller = AVPictureInPictureController(contentSource: source)
        controller.delegate = self
        controller.canStartPictureInPictureAutomaticallyFromInline = isEnabled
        controller.requiresLinearPlayback = true
        self.pipController = controller
    }
    #endif

    func setEnabled(_ enabled: Bool) {
        isEnabled = enabled
        #if os(iOS)
        pipController?.canStartPictureInPictureAutomaticallyFromInline = enabled && isSessionActive
        if !enabled {
            stop()
        } else if isSessionActive {
            enqueueCurrentFrame()
            startKeepaliveIfNeeded()
        }
        #endif
    }

    /// Marks the session active and primes the display layer so iOS can auto-enter PiP on background.
    func activate(state: PiPAnnotationState, screenshot: CGImage?) {
        isSessionActive = true
        currentState = state
        if let screenshot { currentScreenshot = screenshot }
        guard isEnabled else { return }
        #if os(iOS)
        if pipController == nil {
            configurePiPControllerIfSupported()
        }
        pipController?.canStartPictureInPictureAutomaticallyFromInline = true
        enqueueCurrentFrame()
        startKeepaliveIfNeeded()
        #endif
    }

    /// Updates the rendered PiP content immediately (red box, Chinese annotation, or phase change).
    func update(state: PiPAnnotationState, screenshot: CGImage? = nil) {
        currentState = state
        if let screenshot { currentScreenshot = screenshot }
        guard isEnabled, isSessionActive else { return }
        #if os(iOS)
        enqueueCurrentFrame()
        #endif
    }

    /// Updates only the cached screenshot thumbnail without overriding the active annotation text.
    func updateScreenshot(_ screenshot: CGImage) {
        currentScreenshot = screenshot
    }

    /// Attempts to start PiP explicitly when transitioning to background while active.
    func startIfPossible() {
        guard isEnabled, isSessionActive else { return }
        #if os(iOS)
        enqueueCurrentFrame()
        guard let controller = pipController else { return }
        controller.canStartPictureInPictureAutomaticallyFromInline = true
        if !controller.isPictureInPictureActive, controller.isPictureInPicturePossible {
            controller.startPictureInPicture()
            KairosLog.info(.loop, source: "PiP", "Requested PiP start")
        }
        #endif
    }

    /// Cleanly stops PiP and cancels keepalive without touching AVAudioSession.
    func stop() {
        isSessionActive = false
        keepaliveTask?.cancel()
        keepaliveTask = nil
        #if os(iOS)
        pipController?.canStartPictureInPictureAutomaticallyFromInline = false
        if let controller = pipController, controller.isPictureInPictureActive {
            controller.stopPictureInPicture()
        }
        displayLayer.sampleBufferRenderer.flush(removingDisplayedImage: true)
        #endif
        isPictureInPictureActive = false
    }

    /// Synchronous teardown for `applicationWillTerminate` so no black PiP window remains.
    func stopSynchronouslyForTermination() {
        stop()
        currentScreenshot = nil
    }

    #if os(iOS)
    private func startKeepaliveIfNeeded() {
        guard keepaliveTask == nil else { return }
        keepaliveTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard !Task.isCancelled, let self, self.isSessionActive, self.isEnabled else { break }
                self.enqueueCurrentFrame()
            }
        }
    }

    private func enqueueCurrentFrame() {
        let renderer = displayLayer.sampleBufferRenderer
        if renderer.status == .failed || renderer.requiresFlushToResumeDecoding {
            renderer.flush()
        }
        guard renderer.isReadyForMoreMediaData else { return }
        guard let sample = self.renderer.renderSampleBuffer(
            state: currentState,
            screenshot: currentScreenshot
        ) else {
            return
        }
        renderer.enqueue(sample)
    }
    #endif
}

#if os(iOS)
extension KairosPiPController: AVPictureInPictureControllerDelegate {
    nonisolated func pictureInPictureControllerDidStartPictureInPicture(
        _ pictureInPictureController: AVPictureInPictureController
    ) {
        Task { @MainActor in
            self.isPictureInPictureActive = true
            self.enqueueCurrentFrame()
            KairosLog.info(.loop, source: "PiP", "PiP floating annotation started")
        }
    }

    nonisolated func pictureInPictureControllerDidStopPictureInPicture(
        _ pictureInPictureController: AVPictureInPictureController
    ) {
        Task { @MainActor in
            self.isPictureInPictureActive = false
            KairosLog.info(.loop, source: "PiP", "PiP floating annotation stopped")
        }
    }

    nonisolated func pictureInPictureController(
        _ pictureInPictureController: AVPictureInPictureController,
        failedToStartPictureInPictureWithError error: any Error
    ) {
        let msg = error.localizedDescription
        Task { @MainActor in
            self.isPictureInPictureActive = false
            KairosLog.warn(.loop, source: "PiP", "PiP failed to start: \(msg)")
        }
    }
}

extension KairosPiPController: AVPictureInPictureSampleBufferPlaybackDelegate {
    nonisolated func pictureInPictureController(
        _ pictureInPictureController: AVPictureInPictureController,
        setPlaying playing: Bool
    ) {
        // Always-live annotation stream; keep playing.
    }

    nonisolated func pictureInPictureControllerTimeRangeForPlayback(
        _ pictureInPictureController: AVPictureInPictureController
    ) -> CMTimeRange {
        CMTimeRange(start: .zero, duration: .positiveInfinity)
    }

    nonisolated func pictureInPictureControllerIsPlaybackPaused(
        _ pictureInPictureController: AVPictureInPictureController
    ) -> Bool {
        false
    }

    nonisolated func pictureInPictureController(
        _ pictureInPictureController: AVPictureInPictureController,
        didTransitionToRenderSize newRenderSize: CMVideoDimensions
    ) {
        Task { @MainActor in
            self.enqueueCurrentFrame()
        }
    }

    nonisolated func pictureInPictureController(
        _ pictureInPictureController: AVPictureInPictureController,
        skipByInterval skipInterval: CMTime,
        completion completionHandler: @escaping () -> Void
    ) {
        completionHandler()
    }
}

/// Invisible in-window host view that attaches `AVSampleBufferDisplayLayer` to the active window
/// so iOS permits `canStartPictureInPictureAutomaticallyFromInline = true`.
struct KairosPiPHostView: UIViewRepresentable {
    let displayLayer: AVSampleBufferDisplayLayer

    func makeUIView(context: Context) -> LayerHostUIView {
        let view = LayerHostUIView(displayLayer: displayLayer)
        view.isUserInteractionEnabled = false
        view.backgroundColor = .clear
        return view
    }

    func updateUIView(_ uiView: LayerHostUIView, context: Context) {
        uiView.attachIfNeeded(displayLayer)
    }

    final class LayerHostUIView: UIView {
        private weak var hostedLayer: AVSampleBufferDisplayLayer?

        init(displayLayer: AVSampleBufferDisplayLayer) {
            super.init(frame: CGRect(x: 0, y: 0, width: 36, height: 14))
            attachIfNeeded(displayLayer)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

        func attachIfNeeded(_ sampleLayer: AVSampleBufferDisplayLayer) {
            if hostedLayer !== sampleLayer {
                hostedLayer?.removeFromSuperlayer()
                layer.addSublayer(sampleLayer)
                hostedLayer = sampleLayer
            }
            sampleLayer.frame = bounds
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            hostedLayer?.frame = bounds
        }
    }
}
#endif
