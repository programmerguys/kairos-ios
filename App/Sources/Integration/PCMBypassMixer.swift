import Foundation

/// Bypass mix for the screen recorder: the mic track (which echo cancellation has scrubbed of
/// Kairos's own voice) gets the AI's PCM added back in, so a recording has both sides of the
/// conversation without opening a second capture session. AI audio is resampled to the mic rate
/// and queued; each mic buffer consumes as much of the queue as it covers.
struct PCMBypassMixer {
    private(set) var queue: [Int16] = []
    var targetRate: Double

    init(targetRate: Double) { self.targetRate = targetRate }

    mutating func pushAI(pcm16: Data, sampleRate: Double) {
        let source = pcm16.withUnsafeBytes { Array($0.bindMemory(to: Int16.self)) }
        guard !source.isEmpty, sampleRate > 0, targetRate > 0 else { return }
        if sampleRate == targetRate { queue += source; return }
        let ratio = sampleRate / targetRate
        let count = Int(Double(source.count) / ratio)
        queue.reserveCapacity(queue.count + count)
        for i in 0..<count {
            let x = Double(i) * ratio
            let i0 = min(Int(x), source.count - 1), i1 = min(i0 + 1, source.count - 1)
            let f = x - Double(i0)
            queue.append(Int16(Double(source[i0]) * (1 - f) + Double(source[i1]) * f))
        }
    }

    /// Returns `mic` with queued AI samples summed in (clipped to Int16).
    mutating func mix(mic: Data) -> Data {
        guard !queue.isEmpty else { return mic }
        var out = mic
        let take = min(queue.count, mic.count / 2)
        out.withUnsafeMutableBytes { raw in
            let samples = raw.bindMemory(to: Int16.self)
            for i in 0..<take {
                samples[i] = Int16(clamping: Int32(samples[i]) + Int32(queue[i]))
            }
        }
        queue.removeFirst(take)
        return out
    }

    mutating func reset() { queue.removeAll() }
}
