@preconcurrency import AVFoundation
import CoreMedia
import CoreVideo
import Foundation
#if canImport(Photos)
import Photos
#endif

/// A tapped PCM16 audio buffer passed from the existing audio pipeline (mic + playback mix).
/// `AutoScreenRecorder` never opens a second microphone or audio input engine.
public struct RecordedPCMBuffer: Sendable {
    public let pcm16Data: Data
    public let sampleRate: Double
    public let channelCount: Int
    public let presentationTime: CMTime

    public init(pcm16Data: Data, sampleRate: Double = 24_000, channelCount: Int = 1, presentationTime: CMTime) {
        self.pcm16Data = pcm16Data
        self.sampleRate = sampleRate
        self.channelCount = channelCount
        self.presentationTime = presentationTime
    }
}

/// Abstraction for saving the finished MP4 recording to the user's Photos library.
public protocol PhotoLibrarySaverProtocol: Sendable {
    func saveVideoToPhotos(fileURL: URL) async throws
}

/// Default Apple Photos saver using `PHPhotoLibrary`.
public struct SystemPhotoLibrarySaver: PhotoLibrarySaverProtocol {
    public init() {}

    public func saveVideoToPhotos(fileURL: URL) async throws {
        #if canImport(Photos)
        let status = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
        guard status == .authorized || status == .limited else {
            throw AutoScreenRecorderError.photosAuthorizationDenied
        }
        try await PHPhotoLibrary.shared().performChanges {
            PHAssetChangeRequest.creationRequestForAssetFromVideo(atFileURL: fileURL)
        }
        #else
        throw AutoScreenRecorderError.photosUnavailable
        #endif
    }
}

public enum AutoScreenRecorderError: Error, LocalizedError, Sendable, Equatable {
    case alreadyRecording
    case notRecording
    case writerSetupFailed(String)
    case photosAuthorizationDenied
    case photosUnavailable

    public var errorDescription: String? {
        switch self {
        case .alreadyRecording: "Screen recorder is already active"
        case .notRecording: "Screen recorder is not active"
        case .writerSetupFailed(let detail): "AVAssetWriter setup failed: \(detail)"
        case .photosAuthorizationDenied: "Photos library permission denied"
        case .photosUnavailable: "Photos framework unavailable on this platform"
        }
    }
}

/// Passive MP4 screen + audio recorder that taps PCM buffers from the existing audio pipeline
/// and screen frames (`CVPixelBuffer`), muxes them via `AVAssetWriter`, and saves to Photos.
///
/// Crucially, it **never** starts a second microphone capture session, preventing audio-session
/// contention with hardware AEC / WebRTC / realtime voice models.
public actor AutoScreenRecorder {
    private let photoSaver: any PhotoLibrarySaverProtocol
    private var assetWriter: AVAssetWriter?
    private var videoInput: AVAssetWriterInput?
    private var pixelBufferAdaptor: AVAssetWriterInputPixelBufferAdaptor?
    private var audioInput: AVAssetWriterInput?
    private var outputURL: URL?
    private var sessionStarted = false
    public private(set) var videoFramesWritten: Int = 0
    public private(set) var audioBuffersWritten: Int = 0

    public init(photoSaver: any PhotoLibrarySaverProtocol = SystemPhotoLibrarySaver()) {
        self.photoSaver = photoSaver
    }

    public var isRecording: Bool {
        assetWriter != nil
    }

    /// Starts an MP4 recording session with H.264 video and AAC audio inputs.
    public func startRecording(
        outputURL: URL? = nil,
        videoWidth: Int,
        videoHeight: Int,
        audioSampleRate: Double = 24_000,
        audioChannels: Int = 1
    ) throws {
        guard assetWriter == nil else { throw AutoScreenRecorderError.alreadyRecording }

        let targetURL = outputURL ?? FileManager.default.temporaryDirectory
            .appendingPathComponent("kairos-recording-\(UUID().uuidString).mp4")
        if FileManager.default.fileExists(atPath: targetURL.path) {
            try? FileManager.default.removeItem(at: targetURL)
        }

        let writer = try AVAssetWriter(outputURL: targetURL, fileType: .mp4)

        let videoSettings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: max(16, videoWidth),
            AVVideoHeightKey: max(16, videoHeight),
        ]
        let vInput = AVAssetWriterInput(mediaType: .video, outputSettings: videoSettings)
        vInput.expectsMediaDataInRealTime = true
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: vInput,
            sourcePixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String: Int(kCVPixelFormatType_32BGRA),
                kCVPixelBufferWidthKey as String: max(16, videoWidth),
                kCVPixelBufferHeightKey as String: max(16, videoHeight),
            ]
        )
        guard writer.canAdd(vInput) else {
            throw AutoScreenRecorderError.writerSetupFailed("Cannot add video input")
        }
        writer.add(vInput)

        let audioSettings: [String: Any] = [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: audioSampleRate,
            AVNumberOfChannelsKey: audioChannels,
            AVEncoderBitRateKey: 64_000,
        ]
        let aInput = AVAssetWriterInput(mediaType: .audio, outputSettings: audioSettings)
        aInput.expectsMediaDataInRealTime = true
        guard writer.canAdd(aInput) else {
            throw AutoScreenRecorderError.writerSetupFailed("Cannot add audio input")
        }
        writer.add(aInput)

        guard writer.startWriting() else {
            throw AutoScreenRecorderError.writerSetupFailed(writer.error?.localizedDescription ?? "startWriting failed")
        }

        self.assetWriter = writer
        self.videoInput = vInput
        self.pixelBufferAdaptor = adaptor
        self.audioInput = aInput
        self.outputURL = targetURL
        self.sessionStarted = false
        self.videoFramesWritten = 0
        self.audioBuffersWritten = 0
    }

    /// Appends a screen video frame (`CVPixelBuffer`) to the active MP4 writer.
    @discardableResult
    public func appendVideoFrame(_ pixelBuffer: CVPixelBuffer, presentationTime: CMTime) -> Bool {
        guard let writer = assetWriter, let vInput = videoInput, let adaptor = pixelBufferAdaptor else {
            return false
        }
        if !sessionStarted {
            writer.startSession(atSourceTime: presentationTime)
            sessionStarted = true
        }
        guard vInput.isReadyForMoreMediaData else { return false }
        let ok = adaptor.append(pixelBuffer, withPresentationTime: presentationTime)
        if ok { videoFramesWritten += 1 }
        return ok
    }

    /// Appends a bypassed PCM16 audio buffer from the existing audio pipeline (zero second mic).
    @discardableResult
    public func appendAudioPCM(_ buffer: RecordedPCMBuffer) -> Bool {
        guard let writer = assetWriter, let aInput = audioInput, !buffer.pcm16Data.isEmpty else {
            return false
        }
        if !sessionStarted {
            writer.startSession(atSourceTime: buffer.presentationTime)
            sessionStarted = true
        }
        guard aInput.isReadyForMoreMediaData,
              let sampleBuffer = Self.makePCMSampleBuffer(from: buffer)
        else { return false }

        let ok = aInput.append(sampleBuffer)
        if ok { audioBuffersWritten += 1 }
        return ok
    }

    /// Finishes writing the MP4 and optionally saves it into the user's Photos library.
    public func stopRecording(saveToPhotos: Bool = true) async throws -> URL {
        guard let writer = assetWriter, let targetURL = outputURL else {
            throw AutoScreenRecorderError.notRecording
        }
        videoInput?.markAsFinished()
        audioInput?.markAsFinished()

        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            writer.finishWriting {
                cont.resume()
            }
        }

        self.assetWriter = nil
        self.videoInput = nil
        self.pixelBufferAdaptor = nil
        self.audioInput = nil
        self.outputURL = nil
        self.sessionStarted = false

        if let error = writer.error {
            throw error
        }
        if saveToPhotos {
            try await photoSaver.saveVideoToPhotos(fileURL: targetURL)
        }
        return targetURL
    }

    // MARK: - PCM -> CMSampleBuffer

    private static func makePCMSampleBuffer(from buffer: RecordedPCMBuffer) -> CMSampleBuffer? {
        let bytesPerSample = 2
        let frameCount = buffer.pcm16Data.count / (bytesPerSample * max(1, buffer.channelCount))
        guard frameCount > 0 else { return nil }

        var asbd = AudioStreamBasicDescription(
            mSampleRate: buffer.sampleRate,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked,
            mBytesPerPacket: UInt32(bytesPerSample * buffer.channelCount),
            mFramesPerPacket: 1,
            mBytesPerFrame: UInt32(bytesPerSample * buffer.channelCount),
            mChannelsPerFrame: UInt32(buffer.channelCount),
            mBitsPerChannel: 16,
            mReserved: 0
        )

        var formatDesc: CMAudioFormatDescription?
        let fmtStatus = CMAudioFormatDescriptionCreate(
            allocator: kCFAllocatorDefault,
            asbd: &asbd,
            layoutSize: 0,
            layout: nil,
            magicCookieSize: 0,
            magicCookie: nil,
            extensions: nil,
            formatDescriptionOut: &formatDesc
        )
        guard fmtStatus == noErr, let formatDesc else { return nil }

        var blockBuffer: CMBlockBuffer?
        let dataCount = buffer.pcm16Data.count
        let blockStatus = CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault,
            memoryBlock: nil,
            blockLength: dataCount,
            blockAllocator: kCFAllocatorDefault,
            customBlockSource: nil,
            offsetToData: 0,
            dataLength: dataCount,
            flags: 0,
            blockBufferOut: &blockBuffer
        )
        guard blockStatus == kCMBlockBufferNoErr, let blockBuffer else { return nil }

        let replaceStatus = buffer.pcm16Data.withUnsafeBytes { rawPtr in
            CMBlockBufferReplaceDataBytes(
                with: rawPtr.baseAddress!,
                blockBuffer: blockBuffer,
                offsetIntoDestination: 0,
                dataLength: dataCount
            )
        }
        guard replaceStatus == kCMBlockBufferNoErr else { return nil }

        var sampleBuffer: CMSampleBuffer?
        let sampleStatus = CMAudioSampleBufferCreateReadyWithPacketDescriptions(
            allocator: kCFAllocatorDefault,
            dataBuffer: blockBuffer,
            formatDescription: formatDesc,
            sampleCount: frameCount,
            presentationTimeStamp: buffer.presentationTime,
            packetDescriptions: nil,
            sampleBufferOut: &sampleBuffer
        )
        guard sampleStatus == noErr else { return nil }
        return sampleBuffer
    }
}
