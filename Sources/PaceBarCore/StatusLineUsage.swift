import Foundation

/// Usage limits as Claude Code reports them to its status line command, with nothing else.
///
/// Claude Code pipes a JSON description of the session to the status line command on every
/// update. For Pro, Max and Ultra plans it includes `rate_limits.five_hour` and
/// `rate_limits.seven_day`, each with `used_percentage` (0 to 100) and `resets_at` (Unix
/// seconds). `pacebar-statusline` keeps only those four numbers and writes them to
/// `fileURL`, where PaceBar reads them. No token, Keychain item or network request is involved.
public struct StatusLineUsage: Equatable, Sendable {
    public struct Window: Equatable, Sendable {
        public let usedPercentage: Double
        public let resetsAt: Date

        public init(usedPercentage: Double, resetsAt: Date) {
            self.usedPercentage = usedPercentage
            self.resetsAt = resetsAt
        }
    }

    public let fiveHour: Window?
    public let sevenDay: Window?
    /// When Claude Code last reported these numbers.
    public let observedAt: Date

    public init(fiveHour: Window?, sevenDay: Window?, observedAt: Date) {
        self.fiveHour = fiveHour
        self.sevenDay = sevenDay
        self.observedAt = observedAt
    }

    /// Status line input is a few KB. Anything far past that isn't Claude Code's.
    public static let maxInputSize = 1 << 20
    /// The file holds four numbers and a date.
    public static let maxFileSize = 4096

    static let fiveHourLength: TimeInterval = 5 * 3600
    static let weekLength: TimeInterval = 7 * 86400

    /// `~/Library/Application Support/PaceBar/statusline-usage.json`. Written only by
    /// `pacebar-statusline`, read only by PaceBar.
    public static func fileURL(home: URL) -> URL {
        home.appendingPathComponent("Library", isDirectory: true)
            .appendingPathComponent("Application Support", isDirectory: true)
            .appendingPathComponent("PaceBar", isDirectory: true)
            .appendingPathComponent("statusline-usage.json", isDirectory: false)
    }

    // MARK: Claude Code's status line input

    /// Picks the two limits out of Claude Code's status line JSON. Every other field (folder,
    /// session id, transcript path, model, cost) is ignored and never stored. Nil when the input
    /// has neither limit: an API-key or gateway login, or a session that hasn't had a reply yet.
    public static func parse(statusLineInput data: Data, now: Date) -> StatusLineUsage? {
        guard data.count <= maxInputSize,
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let limits = object["rate_limits"] as? [String: Any]
        else { return nil }
        let fiveHour = window(limits["five_hour"])
        let sevenDay = window(limits["seven_day"])
        guard fiveHour != nil || sevenDay != nil else { return nil }
        return StatusLineUsage(fiveHour: fiveHour, sevenDay: sevenDay, observedAt: now)
    }

    private static func window(_ value: Any?) -> Window? {
        guard let dict = value as? [String: Any],
              let used = number(dict["used_percentage"]), UsageBucket.isPlausible(used),
              let resets = number(dict["resets_at"]), resets > 0, resets < 1e11
        else { return nil }
        return Window(usedPercentage: used, resetsAt: Date(timeIntervalSince1970: resets))
    }

    private static func number(_ value: Any?) -> Double? {
        // JSONSerialization gives booleans as NSNumber too; they aren't numbers here.
        guard let n = value as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID() else { return nil }
        let d = n.doubleValue
        return d.isFinite ? d : nil
    }

    // MARK: The shared file

    /// The file's whole content: `{"five_hour":{"used_percentage":…,"resets_at":…},"seven_day":…,"observed_at":…}`.
    public func encoded() -> Data {
        var object: [String: Any] = ["observed_at": observedAt.timeIntervalSince1970]
        for (key, window) in [("five_hour", fiveHour), ("seven_day", sevenDay)] {
            guard let window else { continue }
            object[key] = ["used_percentage": window.usedPercentage, "resets_at": window.resetsAt.timeIntervalSince1970]
        }
        return (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])) ?? Data()
    }

    /// Reads the file back. Nil for anything malformed, oversized or without either limit.
    public static func decode(_ data: Data) -> StatusLineUsage? {
        guard data.count <= maxFileSize,
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let observed = number(object["observed_at"]), observed > 0, observed < 1e11
        else { return nil }
        let fiveHour = window(object["five_hour"])
        let sevenDay = window(object["seven_day"])
        guard fiveHour != nil || sevenDay != nil else { return nil }
        return StatusLineUsage(fiveHour: fiveHour, sevenDay: sevenDay, observedAt: Date(timeIntervalSince1970: observed))
    }

    /// Whether `pacebar-statusline` should rewrite the file: the numbers changed, or the last
    /// write is a minute old (so PaceBar can say how recent the reading is).
    public func shouldReplace(_ existing: StatusLineUsage?) -> Bool {
        guard let existing else { return true }
        return existing.fiveHour != fiveHour || existing.sevenDay != sevenDay
            || observedAt.timeIntervalSince(existing.observedAt) >= 60
    }

    // MARK: Display

    /// The limits as PaceBar shows them at `now`.
    ///
    /// Claude Code only reports while it's in use, so a reading can outlive its window. Once a
    /// window has reset, nothing can have been used in the new one without Claude Code
    /// reporting it, so it shows 0%. A new weekly window starts exactly a week later. A new
    /// 5-hour window starts with the next message, so its reset time is unknown until then.
    public func usageResponse(now: Date) -> UsageResponse {
        var session: UsageBucket?
        if let fiveHour {
            session = fiveHour.resetsAt > now
                ? UsageBucket(utilization: fiveHour.usedPercentage, resetsAt: fiveHour.resetsAt)
                : UsageBucket(utilization: 0, resetsAt: nil)
        }
        var weekly: UsageBucket?
        if let sevenDay {
            if sevenDay.resetsAt > now {
                weekly = UsageBucket(utilization: sevenDay.usedPercentage, resetsAt: sevenDay.resetsAt)
            } else {
                let weeks = (now.timeIntervalSince(sevenDay.resetsAt) / Self.weekLength).rounded(.down) + 1
                weekly = UsageBucket(utilization: 0, resetsAt: sevenDay.resetsAt.addingTimeInterval(weeks * Self.weekLength))
            }
        }
        return UsageResponse(fiveHour: session, sevenDay: weekly)
    }

    /// What `pacebar-statusline` prints for Claude Code's status line, such as `5h 42% · 7d 18%`.
    public var statusText: String {
        [("5h", fiveHour), ("7d", sevenDay)]
            .compactMap { label, window in window.map { "\(label) \(Int($0.usedPercentage.rounded()))%" } }
            .joined(separator: " · ")
    }
}

/// Adds or removes `pacebar-statusline` as Claude Code's status line in `~/.claude/settings.json`.
/// Pure: takes the file's bytes and returns new bytes or the reason it won't change them.
public enum StatusLineInstaller {
    public enum Outcome: Equatable, Sendable {
        /// Write these bytes to settings.json.
        case write(Data)
        /// The status line is already this command (install) or not this command (uninstall).
        case unchanged
        /// Another status line is set. It's left alone; the person can add PaceBar to it.
        case otherStatusLine(String)
        /// settings.json isn't a JSON object, so it's left alone.
        case invalidSettings
    }

    /// - Parameters:
    ///   - settings: settings.json's bytes, or nil when it doesn't exist yet.
    ///   - command: the status line command, the helper's quoted path.
    public static func install(settings: Data?, command: String) -> Outcome {
        guard var object = parse(settings) else { return .invalidSettings }
        if let existing = object["statusLine"] {
            let existingCommand = (existing as? [String: Any])?["command"] as? String
            if existingCommand == command { return .unchanged }
            return .otherStatusLine(existingCommand ?? "(not a command)")
        }
        object["statusLine"] = ["type": "command", "command": command]
        return serialize(object)
    }

    /// Removes the status line only if it is exactly `command`.
    public static func uninstall(settings: Data?, command: String) -> Outcome {
        guard settings != nil else { return .unchanged }
        guard var object = parse(settings) else { return .invalidSettings }
        guard let existing = object["statusLine"] as? [String: Any],
              existing["command"] as? String == command
        else { return .unchanged }
        object.removeValue(forKey: "statusLine")
        return serialize(object)
    }

    /// Wraps a path in single quotes for the shell that Claude Code runs the command with.
    public static func shellQuoted(_ path: String) -> String {
        "'" + path.replacingOccurrences(of: "'", with: #"'\''"#) + "'"
    }

    private static func parse(_ data: Data?) -> [String: Any]? {
        guard let data else { return [:] }
        if data.allSatisfy({ [0x20, 0x09, 0x0A, 0x0D].contains($0) }) { return [:] }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }

    private static func serialize(_ object: [String: Any]) -> Outcome {
        guard var data = try? JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        else { return .invalidSettings }
        data.append(0x0A)
        return .write(data)
    }
}
