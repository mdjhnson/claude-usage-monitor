import XCTest
@testable import PaceBarCore

final class StatusLineUsageTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_780_000_000)

    /// Trimmed from Claude Code's documented status line input.
    private let sample = #"""
    {"session_id":"abc123","transcript_path":"/Users/x/.claude/projects/p/abc123.jsonl","cwd":"/Users/x/secret-project",
     "model":{"id":"claude-opus-5-5","display_name":"Opus"},"cost":{"total_cost_usd":0.01},
     "rate_limits":{"five_hour":{"used_percentage":23.5,"resets_at":1780003600},
                    "seven_day":{"used_percentage":41.2,"resets_at":1780300000}}}
    """#

    private func parse(_ json: String) -> StatusLineUsage? {
        StatusLineUsage.parse(statusLineInput: Data(json.utf8), now: now)
    }

    func testParsesBothLimits() throws {
        let usage = try XCTUnwrap(parse(sample))
        XCTAssertEqual(usage.fiveHour, .init(usedPercentage: 23.5, resetsAt: Date(timeIntervalSince1970: 1_780_003_600)))
        XCTAssertEqual(usage.sevenDay, .init(usedPercentage: 41.2, resetsAt: Date(timeIntervalSince1970: 1_780_300_000)))
        XCTAssertEqual(usage.observedAt, now)
    }

    func testStoresNothingButTheLimits() throws {
        let file = String(decoding: try XCTUnwrap(parse(sample)).encoded(), as: UTF8.self)
        for leaked in ["abc123", "secret-project", "transcript", "Opus", "cost", "/Users"] {
            XCTAssertFalse(file.contains(leaked), "file holds \(leaked)")
        }
        let keys = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(file.utf8)) as? [String: Any]).keys.sorted()
        XCTAssertEqual(keys, ["five_hour", "observed_at", "seven_day"])
    }

    func testOneLimitIsEnough() throws {
        let usage = try XCTUnwrap(parse(#"{"rate_limits":{"seven_day":{"used_percentage":5,"resets_at":1780300000}}}"#))
        XCTAssertNil(usage.fiveHour)
        XCTAssertNotNil(usage.sevenDay)
    }

    func testNoLimits() {
        XCTAssertNil(parse(#"{"model":{"id":"x"}}"#), "API-key logins have no rate_limits")
        XCTAssertNil(parse(#"{"rate_limits":{}}"#))
        XCTAssertNil(parse(#"{"rate_limits":{"spend_limit":{"used_percentage":5,"resets_at":1780300000}}}"#))
        XCTAssertNil(parse("not json"))
        XCTAssertNil(parse("[]"))
    }

    func testRejectsMalformedWindows() {
        XCTAssertNil(parse(#"{"rate_limits":{"five_hour":{"used_percentage":"23","resets_at":1780003600}}}"#))
        XCTAssertNil(parse(#"{"rate_limits":{"five_hour":{"used_percentage":true,"resets_at":1780003600}}}"#))
        XCTAssertNil(parse(#"{"rate_limits":{"five_hour":{"used_percentage":1e9,"resets_at":1780003600}}}"#))
        XCTAssertNil(parse(#"{"rate_limits":{"five_hour":{"used_percentage":5,"resets_at":-1}}}"#))
        XCTAssertNil(parse(#"{"rate_limits":{"five_hour":{"used_percentage":5,"resets_at":1780003600000}}}"#), "milliseconds")
        XCTAssertNil(parse(#"{"rate_limits":{"five_hour":{"used_percentage":5}}}"#))
    }

    func testRejectsOversizedInput() {
        let padding = String(repeating: " ", count: StatusLineUsage.maxInputSize)
        XCTAssertNil(parse(padding + sample))
    }

    func testFileRoundTrip() throws {
        let usage = try XCTUnwrap(parse(sample))
        XCTAssertEqual(StatusLineUsage.decode(usage.encoded()), usage)
        XCTAssertNil(StatusLineUsage.decode(Data(#"{"observed_at":1780000000}"#.utf8)))
        XCTAssertNil(StatusLineUsage.decode(Data(#"{"five_hour":{"used_percentage":5,"resets_at":1780003600}}"#.utf8)))
        XCTAssertNil(StatusLineUsage.decode(Data(repeating: 0x20, count: StatusLineUsage.maxFileSize + 1)))
    }

    func testShouldReplace() throws {
        let usage = try XCTUnwrap(parse(sample))
        XCTAssertTrue(usage.shouldReplace(nil))
        let sameSoon = StatusLineUsage(fiveHour: usage.fiveHour, sevenDay: usage.sevenDay, observedAt: now.addingTimeInterval(10))
        XCTAssertFalse(sameSoon.shouldReplace(usage))
        let sameLater = StatusLineUsage(fiveHour: usage.fiveHour, sevenDay: usage.sevenDay, observedAt: now.addingTimeInterval(60))
        XCTAssertTrue(sameLater.shouldReplace(usage))
        let changed = StatusLineUsage(fiveHour: .init(usedPercentage: 24, resetsAt: usage.fiveHour!.resetsAt), sevenDay: usage.sevenDay, observedAt: now.addingTimeInterval(1))
        XCTAssertTrue(changed.shouldReplace(usage))
    }

    func testUsageResponseBeforeReset() throws {
        let response = try XCTUnwrap(parse(sample)).usageResponse(now: now)
        XCTAssertEqual(response.fiveHour, UsageBucket(utilization: 23.5, resetsAt: Date(timeIntervalSince1970: 1_780_003_600)))
        XCTAssertEqual(response.sevenDay, UsageBucket(utilization: 41.2, resetsAt: Date(timeIntervalSince1970: 1_780_300_000)))
        XCTAssertEqual(response.windows.map(\.kind), [.session, .weekly])
    }

    func testUsageResponseAfterReset() throws {
        let usage = try XCTUnwrap(parse(sample))
        let weeklyReset = Date(timeIntervalSince1970: 1_780_300_000)
        // Ten days after the weekly reset: two resets have passed.
        let later = weeklyReset.addingTimeInterval(10 * 86400)
        let response = usage.usageResponse(now: later)
        XCTAssertEqual(response.fiveHour, UsageBucket(utilization: 0, resetsAt: nil))
        XCTAssertEqual(response.sevenDay, UsageBucket(utilization: 0, resetsAt: weeklyReset.addingTimeInterval(14 * 86400)))
        // Exactly at the reset, the next window ends a week later.
        XCTAssertEqual(usage.usageResponse(now: weeklyReset).sevenDay?.resetsAt, weeklyReset.addingTimeInterval(7 * 86400))
    }

    func testStatusText() throws {
        XCTAssertEqual(try XCTUnwrap(parse(sample)).statusText, "5h 24% · 7d 41%")
        XCTAssertEqual(StatusLineUsage(fiveHour: nil, sevenDay: .init(usedPercentage: 7, resetsAt: now), observedAt: now).statusText, "7d 7%")
    }

    func testFileURL() {
        XCTAssertEqual(StatusLineUsage.fileURL(home: URL(fileURLWithPath: "/Users/me")).path,
                       "/Users/me/Library/Application Support/PaceBar/statusline-usage.json")
    }
}

final class StatusLineInstallerTests: XCTestCase {
    private let command = "'/Applications/PaceBar.app/Contents/MacOS/pacebar-statusline'"

    private func object(_ outcome: StatusLineInstaller.Outcome) throws -> [String: Any] {
        guard case .write(let data) = outcome else { XCTFail("expected a write, got \(outcome)"); return [:] }
        return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    func testInstallIntoMissingOrEmptyFile() throws {
        for settings in [nil, Data(), Data(" \n".utf8), Data("{}".utf8)] {
            let result = try object(StatusLineInstaller.install(settings: settings, command: command))
            let statusLine = try XCTUnwrap(result["statusLine"] as? [String: String])
            XCTAssertEqual(statusLine, ["type": "command", "command": command])
        }
    }

    func testInstallKeepsOtherSettings() throws {
        let settings = Data(#"{"model":"opus","permissions":{"allow":["Bash(ls:*)"]},"env":{"A":"1"}}"#.utf8)
        let result = try object(StatusLineInstaller.install(settings: settings, command: command))
        XCTAssertEqual(result["model"] as? String, "opus")
        XCTAssertEqual((result["permissions"] as? [String: [String]])?["allow"], ["Bash(ls:*)"])
        XCTAssertEqual(result["env"] as? [String: String], ["A": "1"])
        XCTAssertNotNil(result["statusLine"])
    }

    func testInstallLeavesAnotherStatusLineAlone() {
        let settings = Data(#"{"statusLine":{"type":"command","command":"~/.claude/statusline.sh"}}"#.utf8)
        XCTAssertEqual(StatusLineInstaller.install(settings: settings, command: command), .otherStatusLine("~/.claude/statusline.sh"))
    }

    func testInstallTwice() throws {
        guard case .write(let once) = StatusLineInstaller.install(settings: nil, command: command) else { return XCTFail() }
        XCTAssertEqual(StatusLineInstaller.install(settings: once, command: command), .unchanged)
    }

    func testInvalidSettingsAreLeftAlone() {
        XCTAssertEqual(StatusLineInstaller.install(settings: Data("{ broken".utf8), command: command), .invalidSettings)
        XCTAssertEqual(StatusLineInstaller.install(settings: Data("[]".utf8), command: command), .invalidSettings)
        XCTAssertEqual(StatusLineInstaller.uninstall(settings: Data("{ broken".utf8), command: command), .invalidSettings)
    }

    func testUninstallOnlyRemovesOurs() throws {
        let ours = Data(#"{"model":"opus","statusLine":{"type":"command","command":"\#(command)"}}"#.utf8)
        let result = try object(StatusLineInstaller.uninstall(settings: ours, command: command))
        XCTAssertNil(result["statusLine"])
        XCTAssertEqual(result["model"] as? String, "opus")

        let theirs = Data(#"{"statusLine":{"type":"command","command":"other"}}"#.utf8)
        XCTAssertEqual(StatusLineInstaller.uninstall(settings: theirs, command: command), .unchanged)
        XCTAssertEqual(StatusLineInstaller.uninstall(settings: nil, command: command), .unchanged)
    }

    func testShellQuoted() {
        XCTAssertEqual(StatusLineInstaller.shellQuoted("/Applications/PaceBar.app/x"), "'/Applications/PaceBar.app/x'")
        XCTAssertEqual(StatusLineInstaller.shellQuoted("/Users/o'brien/PaceBar.app"), #"'/Users/o'\''brien/PaceBar.app'"#)
    }
}
