import Foundation
import OSLog

/// Severity level for structured diagnostic logs.
public enum LogLevel: String, Sendable, Codable, CaseIterable {
    case debug = "DEBUG"
    case info = "INFO"
    case warning = "WARN"
    case error = "ERROR"
}

/// A redacted, structured diagnostic log entry suitable for in-app inspection.
public struct LogEntry: Identifiable, Sendable, Equatable {
    public let id: UUID
    public let timestamp: Date
    public let level: LogLevel
    public let category: String
    public let message: String

    public init(id: UUID = UUID(), timestamp: Date = Date(), level: LogLevel, category: String, message: String) {
        self.id = id
        self.timestamp = timestamp
        self.level = level
        self.category = category
        self.message = message
    }
}

/// Thread-safe structured logger backed by `os.Logger` with automatic token/secret redaction.
public final class AppLogger: @unchecked Sendable {
    public static let shared = AppLogger()

    private let subsystem = "com.macconnect.macos"
    private let lock = NSLock()
    private var buffer: [LogEntry] = []
    private let maxEntries: Int

    public init(maxEntries: Int = 250) {
        self.maxEntries = maxEntries
    }

    public func log(_ level: LogLevel, category: String, _ message: String) {
        let sanitized = Self.redactSensitive(message)
        let osLogger = Logger(subsystem: subsystem, category: category)
        switch level {
        case .debug:
            osLogger.debug("\(sanitized, privacy: .public)")
        case .info:
            osLogger.info("\(sanitized, privacy: .public)")
        case .warning:
            osLogger.warning("\(sanitized, privacy: .public)")
        case .error:
            osLogger.error("\(sanitized, privacy: .public)")
        }

        let entry = LogEntry(level: level, category: category, message: sanitized)
        lock.lock()
        buffer.append(entry)
        if buffer.count > maxEntries {
            buffer.removeFirst(buffer.count - maxEntries)
        }
        lock.unlock()
    }

    public func recentEntries() -> [LogEntry] {
        lock.lock()
        defer { lock.unlock() }
        return buffer
    }

    public func clear() {
        lock.lock()
        buffer.removeAll()
        lock.unlock()
    }

    /// Redacts bearer tokens, hex secrets, and labeled challenge/key values from log strings.
    public static func redactSensitive(_ input: String) -> String {
        var result = input
        let patterns = [
            #"(?i)(bearer\s+)[A-Za-z0-9._-]+"#,
            #"(?i)(token|refreshToken|accessToken|challenge|secret|signature|textUtf8)\s*[:=]\s*[^\s,;]+"#,
        ]
        for pattern in patterns {
            if let regex = try? NSRegularExpression(pattern: pattern) {
                let range = NSRange(result.startIndex..<result.endIndex, in: result)
                if pattern.contains("bearer") {
                    result = regex.stringByReplacingMatches(in: result, range: range, withTemplate: "$1[REDACTED]")
                } else {
                    result = regex.stringByReplacingMatches(in: result, range: range, withTemplate: "$1=[REDACTED]")
                }
            }
        }
        return result
    }
}
