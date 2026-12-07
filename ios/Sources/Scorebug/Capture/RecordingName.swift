import Foundation

/// The name a recording gets in Photos: "2026-12-06 0855 Eagles vs Hawks.mp4", from when it started
/// (the phone's time zone) and the match in it.
enum RecordingName {
    static let maximumStemLength = 120

    static func fileName(startedAt: Date, title: String?, timeZone: TimeZone = .current) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = timeZone
        formatter.dateFormat = "yyyy-MM-dd HHmm"
        let cleaned = clean(title ?? "")
        let stem = String("\(formatter.string(from: startedAt)) \(cleaned.isEmpty ? "Scorebug" : cleaned)"
            .prefix(maximumStemLength)).trimmingCharacters(in: .whitespaces)
        return stem + ".mp4"
    }

    /// Path separators become "-", control characters and line breaks become spaces, and runs of
    /// whitespace collapse to one.
    private static func clean(_ title: String) -> String {
        let replaced = title.unicodeScalars.map { scalar -> String in
            if scalar == "/" || scalar == ":" { return "-" }
            if CharacterSet.controlCharacters.contains(scalar) || CharacterSet.newlines.contains(scalar) { return " " }
            return String(scalar)
        }.joined()
        return replaced.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }
}

/// What a closed recording is called: the last match that was on air while it recorded,
/// else "<Team> warmup".
enum RecordingTitle {
    static func closing(lastOnAirTitle: String?, teamName: String) -> String {
        if let lastOnAirTitle { return lastOnAirTitle }
        let team = teamName.trimmingCharacters(in: .whitespacesAndNewlines)
        return team.isEmpty ? "Warmup" : "\(team) warmup"
    }
}
