import Foundation

/// Estimates Gemini CLI usage from its **local** session logs only.
///
/// Gemini CLI records every conversation under
/// `~/.gemini/tmp/<project-hash>/chats/` — as JSONL (`session-*.jsonl`, one
/// record per line) in current versions, or as a single JSON document
/// (`session-*.json` with a `messages` array) in older ones. Each model reply
/// is a record with `type: "gemini"`, an ISO-8601 `timestamp`, and a
/// `tokens.total` count. A message may be re-appended when its token count
/// arrives, so records are de-duplicated by `id`.
///
/// This collector never contacts Google: Gemini CLI's terms forbid third-party
/// tools from calling the services behind the CLI with its OAuth login. The
/// numbers are therefore an estimate — model replies counted against a
/// configurable daily request limit (Gemini quotas reset at midnight Pacific).
struct GeminiUsageCollector: UsageCollecting {
    let provider: Provider = .gemini

    static let logsDirectory = "~/.gemini/tmp"
    static let defaultDailyRequestLimit = 1_000
    private static let weekInterval: TimeInterval = 7 * 24 * 3600
    private static let daysPerWeek = 7

    /// One model reply as recorded by Gemini CLI.
    struct Reply: Equatable {
        let id: String
        let timestamp: Date
        let totalTokens: Int
    }

    struct Usage: Equatable {
        let todayRequests: Int
        let weekRequests: Int
        let weekTokens: Int
        let lastActivity: Date?
    }

    func collect() async -> UsageSnapshot {
        guard AuthDetector.current().isConnected(.gemini) else {
            return .disconnected(.gemini)
        }
        let now = Date()
        let files = DataFiles.recentFiles(
            in: DataFiles.expand(Self.logsDirectory),
            extensions: ["jsonl", "json"],
            modifiedAfter: now.addingTimeInterval(-Self.weekInterval)
        ).filter { $0.path.contains("/chats/") }

        guard !files.isEmpty else {
            return .failure(.gemini, message: "No Gemini CLI sessions yet")
        }

        let replies = files.flatMap(Self.replies(in:))
        let limit = AppConfig.shared.geminiDailyRequestLimit ?? Self.defaultDailyRequestLimit
        return Self.snapshot(from: Self.usage(of: replies, now: now), dailyLimit: limit, now: now)
    }

    // MARK: - Aggregation

    static func usage(of replies: [Reply], now: Date) -> Usage {
        let dayStart = pacificDayStart(for: now)
        let weekStart = now.addingTimeInterval(-weekInterval)
        let unique = Dictionary(replies.map { ($0.id, $0) }, uniquingKeysWith: { _, latest in latest }).values
        let week = unique.filter { $0.timestamp >= weekStart && $0.timestamp <= now }

        return Usage(
            todayRequests: week.filter { $0.timestamp >= dayStart }.count,
            weekRequests: week.count,
            weekTokens: week.reduce(0) { $0 + $1.totalTokens },
            lastActivity: week.map(\.timestamp).max()
        )
    }

    static func snapshot(from usage: Usage, dailyLimit: Int, now: Date) -> UsageSnapshot {
        let safeLimit = Double(max(1, dailyLimit))
        let percent: (Int, Double) -> Double = { count, budget in min(100, Double(count) / budget * 100) }
        let dayStart = pacificDayStart(for: now)

        return UsageSnapshot(
            provider: .gemini,
            isConnected: true,
            dailyPercent: percent(usage.todayRequests, safeLimit),
            weeklyPercent: percent(usage.weekRequests, safeLimit * Double(daysPerWeek)),
            dailyResetAt: pacificCalendar.date(byAdding: .day, value: 1, to: dayStart),
            weeklyResetAt: nil,
            totalTokens: usage.weekTokens,
            planLabel: "est.",
            updatedAt: usage.lastActivity ?? now,
            error: nil
        )
    }

    private static let pacificCalendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "America/Los_Angeles") ?? .current
        return calendar
    }()

    static func pacificDayStart(for date: Date) -> Date {
        pacificCalendar.startOfDay(for: date)
    }

    // MARK: - Parsing

    private struct Tokens: Decodable {
        let total: Int?
    }

    private struct Record: Decodable {
        let id: String?
        let type: String?
        let timestamp: String?
        let tokens: Tokens?
    }

    private struct LegacySession: Decodable {
        let messages: [Record]?
    }

    static func replies(in url: URL) -> [Reply] {
        if url.pathExtension.lowercased() == "json" {
            guard let data = FileManager.default.contents(atPath: url.path),
                  let session = try? JSONDecoder().decode(LegacySession.self, from: data) else {
                return []
            }
            return (session.messages ?? []).compactMap(reply(from:))
        }
        var result: [Reply] = []
        DataFiles.forEachLine(in: url) { line in
            if let reply = reply(fromLine: line) { result.append(reply) }
        }
        return result
    }

    static func reply(fromLine line: String) -> Reply? {
        // Cheap pre-filter: skip user / info / metadata lines without decoding.
        guard line.contains("\"gemini\""), let data = line.data(using: .utf8),
              let record = try? JSONDecoder().decode(Record.self, from: data) else {
            return nil
        }
        return reply(from: record)
    }

    private static func reply(from record: Record) -> Reply? {
        guard record.type == "gemini", let id = record.id,
              let timestamp = parseDate(record.timestamp) else {
            return nil
        }
        return Reply(id: id, timestamp: timestamp, totalTokens: record.tokens?.total ?? 0)
    }

    private static func parseDate(_ stamp: String?) -> Date? {
        guard let stamp else { return nil }
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return fractional.date(from: stamp) ?? ISO8601DateFormatter().date(from: stamp)
    }
}
