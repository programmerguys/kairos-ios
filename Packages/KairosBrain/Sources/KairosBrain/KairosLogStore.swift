import Foundation

/// High-level diagnostic channels across Kairos.
public enum KairosLogCategory: String, CaseIterable, Identifiable, Codable, Sendable {
    case webrtc
    case audio
    case brain
    case device
    case loop
    case error

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .webrtc: return "WebRTC"
        case .audio: return "语音"
        case .brain: return "大脑"
        case .device: return "操控"
        case .loop: return "循环"
        case .error: return "错误"
        }
    }
}

/// Severity level for a diagnostic log entry.
public enum KairosLogLevel: String, CaseIterable, Identifiable, Codable, Sendable {
    case debug
    case info
    case warn
    case error

    public var id: String { rawValue }

    public var shortLabel: String {
        switch self {
        case .debug: return "DBG"
        case .info: return "INF"
        case .warn: return "WRN"
        case .error: return "ERR"
        }
    }
}

/// One immutable, pre-redacted diagnostic event stored in `KairosLogStore`.
public struct KairosLogEntry: Identifiable, Codable, Equatable, Sendable {
    public let id: UUID
    public let timestamp: Date
    public let category: KairosLogCategory
    public let level: KairosLogLevel
    public let source: String
    public let message: String
    public let metadata: [String: String]

    public init(
        id: UUID = UUID(),
        timestamp: Date = Date(),
        category: KairosLogCategory,
        level: KairosLogLevel,
        source: String,
        message: String,
        metadata: [String: String] = [:]
    ) {
        self.id = id
        self.timestamp = timestamp
        self.category = category
        self.level = level
        self.source = source
        self.message = KairosLogRedactor.redact(message)
        self.metadata = KairosLogRedactor.redact(metadata: metadata)
    }

    public var formattedTimestamp: String {
        Self.displayFormatter.string(from: timestamp)
    }

    public var formattedLine: String {
        var line = "[\(formattedTimestamp)] [\(level.shortLabel)] [\(category.displayName)/\(source)] \(message)"
        if !metadata.isEmpty {
            let pairs = metadata.keys.sorted().map { "\($0)=\(metadata[$0] ?? "")" }.joined(separator: " ")
            line += " | \(pairs)"
        }
        return line
    }

    private static let displayFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "HH:mm:ss.SSS"
        return formatter
    }()
}

/// Redacts tokens, cookies, authorization headers, and API keys before any log is stored or exported.
public enum KairosLogRedactor {
    private static let sensitiveKeyTokens = [
        "token", "authorization", "cookie", "secret", "password", "apikey", "api_key", "credential", "bearer"
    ]

    private static let patterns: [(regex: NSRegularExpression, replacement: String)] = {
        let specs: [(String, String)] = [
            // Authorization / Bearer headers
            (#"(?i)(Bearer\s+)[A-Za-z0-9._~+/=-]{8,}"#, "$1[REDACTED]"),
            (#"(?i)((?:Authorization|Cookie|Set-Cookie|x-goog-api-key)\s*[:=]\s*)([^\s,;\"']+)"#, "$1[REDACTED]"),
            // Provider API keys (OpenAI/DashScope/Gemini/Fish Audio/GitHub)
            (#"\b(sk-[A-Za-z0-9_-]{12,}|AIza[0-9A-Za-z_-]{20,}|fa-[A-Za-z0-9_-]{12,}|gh[pousr]_[A-Za-z0-9]{20,})\b"#, "[REDACTED_KEY]"),
            // JWTs (header.payload.signature)
            (#"\beyJ[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]{10,}\b"#, "[REDACTED_JWT]")
        ]
        return specs.compactMap { pattern, replacement in
            guard let regex = try? NSRegularExpression(pattern: pattern) else { return nil }
            return (regex, replacement)
        }
    }()

    public static func redact(_ text: String) -> String {
        guard !text.isEmpty else { return text }
        var result = text
        for item in patterns {
            let range = NSRange(result.startIndex..<result.endIndex, in: result)
            result = item.regex.stringByReplacingMatches(in: result, range: range, withTemplate: item.replacement)
        }
        return result
    }

    public static func redact(metadata: [String: String]) -> [String: String] {
        guard !metadata.isEmpty else { return [:] }
        var cleaned: [String: String] = [:]
        cleaned.reserveCapacity(metadata.count)
        for (key, value) in metadata {
            let lower = key.lowercased()
            if sensitiveKeyTokens.contains(where: { lower.contains($0) }) {
                cleaned[key] = "[REDACTED]"
            } else {
                cleaned[key] = redact(value)
            }
        }
        return cleaned
    }
}

/// Thread-safe, ring-buffered, JSONL-persisted diagnostic log store for Kairos.
/// Safe to call synchronously from any thread, actor, audio tap, or WebRTC callback.
public final class KairosLogStore: @unchecked Sendable {
    public static let shared = KairosLogStore()

    private let lock = NSLock()
    private let maxEntries: Int
    private let maxFileBytes: UInt64
    private let fileURL: URL?
    private let writeQueue = DispatchQueue(label: "io.haipro.kairos.logstore.disk", qos: .utility)

    private var entries: [KairosLogEntry] = []
    private var subscribers: [UUID: @Sendable (KairosLogEntry) -> Void] = [:]

    private static func makeEncoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }

    public init(
        maxEntries: Int = 1000,
        fileURL: URL? = KairosLogStore.defaultLogFileURL(),
        maxFileBytes: UInt64 = 2 * 1024 * 1024
    ) {
        self.maxEntries = max(50, maxEntries)
        self.fileURL = fileURL
        self.maxFileBytes = maxFileBytes
        if let fileURL {
            loadRecentFromDisk(fileURL)
        }
    }

    public static func defaultLogFileURL() -> URL? {
        guard let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first else {
            return nil
        }
        return caches
            .appendingPathComponent("KairosLogs", isDirectory: true)
            .appendingPathComponent("kairos-diagnostics.jsonl")
    }

    @discardableResult
    public func append(
        category: KairosLogCategory,
        level: KairosLogLevel,
        source: String,
        message: String,
        metadata: [String: String] = [:]
    ) -> KairosLogEntry {
        let entry = KairosLogEntry(
            category: category,
            level: level,
            source: source,
            message: message,
            metadata: metadata
        )
        let callbacks: [@Sendable (KairosLogEntry) -> Void]
        lock.lock()
        entries.append(entry)
        if entries.count > maxEntries {
            entries.removeFirst(entries.count - maxEntries)
        }
        callbacks = Array(subscribers.values)
        lock.unlock()

        for callback in callbacks {
            callback(entry)
        }
        if let fileURL {
            persist(entry, to: fileURL)
        }
        return entry
    }

    public func snapshot() -> [KairosLogEntry] {
        lock.lock()
        defer { lock.unlock() }
        return entries
    }

    public func subscribe(_ handler: @escaping @Sendable (KairosLogEntry) -> Void) -> UUID {
        let id = UUID()
        lock.lock()
        subscribers[id] = handler
        lock.unlock()
        return id
    }

    public func unsubscribe(_ id: UUID) {
        lock.lock()
        subscribers.removeValue(forKey: id)
        lock.unlock()
    }

    public func clear() {
        lock.lock()
        entries.removeAll()
        lock.unlock()
        if let fileURL {
            writeQueue.async {
                try? FileManager.default.removeItem(at: fileURL)
            }
        }
    }

    public func exportPlainText(filtered entries: [KairosLogEntry]? = nil) -> String {
        let list = entries ?? snapshot()
        return list.map(\.formattedLine).joined(separator: "\n")
    }

    public func exportJSONLString(filtered entries: [KairosLogEntry]? = nil) -> String {
        let list = entries ?? snapshot()
        let encoder = Self.makeEncoder()
        let lines = list.compactMap { entry -> String? in
            guard let data = try? encoder.encode(entry) else { return nil }
            return String(data: data, encoding: .utf8)
        }
        return lines.joined(separator: "\n") + (lines.isEmpty ? "" : "\n")
    }

    /// Writes the current (or filtered) logs to a shareable `.jsonl` file in the temp directory.
    @discardableResult
    public func exportJSONLFile(filtered entries: [KairosLogEntry]? = nil, directory: URL? = nil) throws -> URL {
        let jsonl = exportJSONLString(filtered: entries)
        let dir = directory ?? FileManager.default.temporaryDirectory
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        let filename = "kairos-logs-\(formatter.string(from: Date())).jsonl"
        let url = dir.appendingPathComponent(filename)
        try jsonl.write(to: url, atomically: true, encoding: .utf8)
        return url
    }

    // MARK: - Disk Persistence

    private func persist(_ entry: KairosLogEntry, to url: URL) {
        let maxBytes = maxFileBytes
        writeQueue.async {
            let encoder = Self.makeEncoder()
            guard let encoded = try? encoder.encode(entry),
                  var line = String(data: encoded, encoding: .utf8)
            else { return }
            line.append("\n")
            guard let data = line.data(using: .utf8) else { return }

            let fm = FileManager.default
            let dir = url.deletingLastPathComponent()
            try? fm.createDirectory(at: dir, withIntermediateDirectories: true)

            if let attrs = try? fm.attributesOfItem(atPath: url.path),
               let size = attrs[.size] as? UInt64,
               size > maxBytes {
                let backup = dir.appendingPathComponent("kairos-diagnostics.prev.jsonl")
                try? fm.removeItem(at: backup)
                try? fm.moveItem(at: url, to: backup)
            }

            if !fm.fileExists(atPath: url.path) {
                fm.createFile(atPath: url.path, contents: data)
            } else if let handle = try? FileHandle(forWritingTo: url) {
                defer { try? handle.close() }
                _ = try? handle.seekToEnd()
                try? handle.write(contentsOf: data)
            }
        }
    }

    private func loadRecentFromDisk(_ url: URL) {
        guard let raw = try? String(contentsOf: url, encoding: .utf8), !raw.isEmpty else { return }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let lines = raw.split(separator: "\n", omittingEmptySubsequences: true)
        let tail = lines.suffix(maxEntries)
        var loaded: [KairosLogEntry] = []
        loaded.reserveCapacity(tail.count)
        for line in tail {
            if let data = line.data(using: .utf8),
               let entry = try? decoder.decode(KairosLogEntry.self, from: data) {
                loaded.append(entry)
            }
        }
        lock.lock()
        entries = loaded
        lock.unlock()
    }
}

/// Global lightweight logging facade backed by `KairosLogStore.shared`.
public enum KairosLog {
    public static func debug(
        _ category: KairosLogCategory,
        source: String,
        _ message: String,
        metadata: [String: String] = [:]
    ) {
        KairosLogStore.shared.append(category: category, level: .debug, source: source, message: message, metadata: metadata)
    }

    public static func info(
        _ category: KairosLogCategory,
        source: String,
        _ message: String,
        metadata: [String: String] = [:]
    ) {
        KairosLogStore.shared.append(category: category, level: .info, source: source, message: message, metadata: metadata)
    }

    public static func warn(
        _ category: KairosLogCategory,
        source: String,
        _ message: String,
        metadata: [String: String] = [:]
    ) {
        KairosLogStore.shared.append(category: category, level: .warn, source: source, message: message, metadata: metadata)
    }

    public static func error(
        _ category: KairosLogCategory,
        source: String,
        _ message: String,
        metadata: [String: String] = [:]
    ) {
        KairosLogStore.shared.append(category: category, level: .error, source: source, message: message, metadata: metadata)
    }
}
