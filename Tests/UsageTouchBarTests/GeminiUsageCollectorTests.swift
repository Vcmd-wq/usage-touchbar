import XCTest
@testable import UsageTouchBar

final class GeminiUsageCollectorTests: XCTestCase {
    private typealias Collector = GeminiUsageCollector

    private func date(_ stamp: String) -> Date {
        ISO8601DateFormatter().date(from: stamp)!
    }

    // MARK: - Line parsing

    func testParsesGeminiReplyLineWithTokens() {
        // Arrange
        let line = #"{"id":"m1","timestamp":"2026-12-07T10:00:00.123Z","type":"gemini","content":"hi","model":"gemini-2.5-pro","tokens":{"input":10,"output":5,"cached":0,"total":15}}"#

        // Act
        let reply = Collector.reply(fromLine: line)

        // Assert
        XCTAssertEqual(reply?.id, "m1")
        XCTAssertEqual(reply?.totalTokens, 15)
        XCTAssertNotNil(reply?.timestamp)
    }

    func testIgnoresUserAndMetadataLines() {
        XCTAssertNil(Collector.reply(fromLine: #"{"id":"u1","timestamp":"2026-12-07T10:00:00Z","type":"user","content":"gemini"}"#))
        XCTAssertNil(Collector.reply(fromLine: #"{"$set":{"lastUpdated":"2026-12-07T10:00:00Z"}}"#))
        XCTAssertNil(Collector.reply(fromLine: "not json \"gemini\""))
    }

    func testReplyWithoutTokensCountsAsZeroTokens() {
        let reply = Collector.reply(fromLine: #"{"id":"m2","timestamp":"2026-12-07T10:00:00Z","type":"gemini","content":""}"#)
        XCTAssertEqual(reply?.totalTokens, 0)
    }

    func testReadsJsonlAndLegacyJsonFiles() throws {
        // Arrange
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let jsonl = dir.appendingPathComponent("session-a.jsonl")
        try """
        {"sessionId":"s","projectHash":"p","startTime":"2026-12-07T09:00:00Z"}
        {"id":"u1","timestamp":"2026-12-07T09:00:01Z","type":"user","content":"q"}
        {"id":"m1","timestamp":"2026-12-07T09:00:02Z","type":"gemini","content":"a"}
        {"id":"m1","timestamp":"2026-12-07T09:00:02Z","type":"gemini","content":"a","tokens":{"total":42}}
        """.write(to: jsonl, atomically: true, encoding: .utf8)
        let legacy = dir.appendingPathComponent("session-b.json")
        try #"{"sessionId":"s","messages":[{"id":"m9","timestamp":"2026-12-07T08:00:00Z","type":"gemini","tokens":{"total":7}}]}"#
            .write(to: legacy, atomically: true, encoding: .utf8)

        // Act
        let fromJsonl = Collector.replies(in: jsonl)
        let fromLegacy = Collector.replies(in: legacy)

        // Assert
        XCTAssertEqual(fromJsonl.map(\.totalTokens), [0, 42])
        XCTAssertEqual(fromLegacy.map(\.id), ["m9"])
    }

    // MARK: - Aggregation

    func testDeduplicatesByIdKeepingLatestRecordAndSplitsPacificDay() {
        // Arrange: now = 2026-12-07 12:00 PT (20:00 UTC); PT day began 08:00 UTC.
        let now = date("2026-12-07T20:00:00Z")
        let replies = [
            Collector.Reply(id: "a", timestamp: date("2026-12-07T09:00:00Z"), totalTokens: 0),
            Collector.Reply(id: "a", timestamp: date("2026-12-07T09:00:00Z"), totalTokens: 100),
            Collector.Reply(id: "b", timestamp: date("2026-12-07T07:59:00Z"), totalTokens: 50),
            Collector.Reply(id: "c", timestamp: date("2026-11-30T19:59:00Z"), totalTokens: 999)
        ]

        // Act
        let usage = Collector.usage(of: replies, now: now)

        // Assert
        XCTAssertEqual(usage.todayRequests, 1)
        XCTAssertEqual(usage.weekRequests, 2)
        XCTAssertEqual(usage.weekTokens, 150)
        XCTAssertEqual(usage.lastActivity, date("2026-12-07T09:00:00Z"))
    }

    func testSnapshotPercentagesAndResetAtNextPacificMidnight() {
        // Arrange
        let now = date("2026-12-07T20:00:00Z")
        let usage = Collector.Usage(todayRequests: 250, weekRequests: 1_400, weekTokens: 5_000, lastActivity: nil)

        // Act
        let snapshot = Collector.snapshot(from: usage, dailyLimit: 1_000, now: now)

        // Assert
        XCTAssertEqual(snapshot.provider, .gemini)
        XCTAssertEqual(snapshot.dailyPercent ?? -1, 25, accuracy: 0.001)
        XCTAssertEqual(snapshot.weeklyPercent ?? -1, 20, accuracy: 0.001)
        XCTAssertEqual(snapshot.dailyResetAt, date("2026-12-08T08:00:00Z"))
        XCTAssertEqual(snapshot.totalTokens, 5_000)
        XCTAssertEqual(snapshot.planLabel, "est.")
    }

    func testSnapshotClampsAtHundredAndGuardsZeroLimit() {
        let usage = Collector.Usage(todayRequests: 5, weekRequests: 5, weekTokens: 0, lastActivity: nil)
        let snapshot = Collector.snapshot(from: usage, dailyLimit: 0, now: Date())
        XCTAssertEqual(snapshot.dailyPercent ?? -1, 100, accuracy: 0.001)
    }

    func testGeminiUsesDailyCaptions() {
        XCTAssertEqual(Provider.gemini.windowCaptions.primary, "Day")
        XCTAssertEqual(Provider.gemini.windowCaptions.secondary, "Wk")
        XCTAssertEqual(Provider.claude.windowCaptions.primary, "5h")
    }
}
