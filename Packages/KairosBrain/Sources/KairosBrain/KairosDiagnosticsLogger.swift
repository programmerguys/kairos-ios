import Foundation

/// Per-turn latency breakdown in milliseconds.
public struct LatencyMetrics: Sendable, Equatable, Codable {
    public var capture: Double
    public var ttft: Double
    public var exec: Double

    public init(capture: Double = 0, ttft: Double = 0, exec: Double = 0) {
        self.capture = capture
        self.ttft = ttft
        self.exec = exec
    }
}

/// Per-modality token usage breakdown for a single turn.
public struct ModalityTokens: Sendable, Equatable, Codable {
    public var textInput: Int
    public var textOutput: Int
    public var imageInput: Int
    public var audioInput: Int
    public var audioOutput: Int

    public init(
        textInput: Int = 0,
        textOutput: Int = 0,
        imageInput: Int = 0,
        audioInput: Int = 0,
        audioOutput: Int = 0
    ) {
        self.textInput = textInput
        self.textOutput = textOutput
        self.imageInput = imageInput
        self.audioInput = audioInput
        self.audioOutput = audioOutput
    }

    public var totalTokens: Int {
        textInput + textOutput + imageInput + audioInput + audioOutput
    }

    enum CodingKeys: String, CodingKey {
        case textInput = "text_input"
        case textOutput = "text_output"
        case imageInput = "image_input"
        case audioInput = "audio_input"
        case audioOutput = "audio_output"
    }
}

/// One full-dimension JSONL record for a turn.
public struct DiagnosticsTurnRecord: Sendable, Equatable, Codable {
    public var timestamp: String
    public var sessionID: String
    public var brain: String
    public var turn: Int
    public var latencyMs: LatencyMetrics
    public var tokens: ModalityTokens
    public var contextFramesKept: Int
    public var costCNYEst: Double
    public var actions: [String]
    public var droppedByFence: Int

    public init(
        timestamp: Date = Date(),
        sessionID: String,
        brain: BrainProviderID,
        turn: Int,
        latencyMs: LatencyMetrics,
        tokens: ModalityTokens,
        contextFramesKept: Int,
        costCNYEst: Double,
        actions: [String],
        droppedByFence: Int = 0
    ) {
        self.timestamp = ISO8601DateFormatter().string(from: timestamp)
        self.sessionID = sessionID
        self.brain = brain.rawValue
        self.turn = turn
        self.latencyMs = latencyMs
        self.tokens = tokens
        self.contextFramesKept = contextFramesKept
        self.costCNYEst = costCNYEst
        self.actions = actions
        self.droppedByFence = droppedByFence
    }

    enum CodingKeys: String, CodingKey {
        case timestamp
        case sessionID = "session_id"
        case brain
        case turn
        case latencyMs = "latency_ms"
        case tokens
        case contextFramesKept = "context_frames_kept"
        case costCNYEst = "cost_cny_est"
        case actions
        case droppedByFence = "dropped_by_fence"
    }
}

/// Transparent real-time diagnostics and cost logger supporting one-click JSONL export.
/// Records all turns without enforcing any artificial step, duration, or cost hard limits.
public actor KairosDiagnosticsLogger {
    private var records: [DiagnosticsTurnRecord] = []
    private let encoder: JSONEncoder

    public init() {
        let enc = JSONEncoder()
        enc.outputFormatting = [.sortedKeys]
        self.encoder = enc
    }

    public func record(_ entry: DiagnosticsTurnRecord) {
        records.append(entry)
    }

    public func allRecords() -> [DiagnosticsTurnRecord] {
        records
    }

    public func totalEstimatedCostCNY() -> Double {
        records.reduce(0) { $0 + $1.costCNYEst }
    }

    public func totalTokens() -> Int {
        records.reduce(0) { $0 + $1.tokens.totalTokens }
    }

    public func clear() {
        records.removeAll()
    }

    /// Encodes all recorded turns as newline-delimited JSON (JSONL).
    public func encodeJSONLString() throws -> String {
        var lines: [String] = []
        lines.reserveCapacity(records.count)
        for entry in records {
            let data = try encoder.encode(entry)
            if let line = String(data: data, encoding: .utf8) {
                lines.append(line)
            }
        }
        return lines.joined(separator: "\n") + (lines.isEmpty ? "" : "\n")
    }

    /// One-click export to a JSONL file on disk.
    @discardableResult
    public func exportJSONL(to url: URL) throws -> URL {
        let jsonl = try encodeJSONLString()
        let directory = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try jsonl.write(to: url, atomically: true, encoding: .utf8)
        return url
    }
}
