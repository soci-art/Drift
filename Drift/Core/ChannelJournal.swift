import Foundation

/// One machine-readable line per step of a channel run.
///
/// The app log is prose: it is what a person reads, and it is the only thing
/// the diagnostics bundle used to carry. A failed flash then had to be parsed
/// with regular expressions to answer "which step, which path, which errno,
/// how long" — the four facts that actually decide where a run died.
///
/// This is that record, written beside it and never instead of it:
///
/// ```json
/// {"channel":"Hotd0g直刷","detail":"handle 42 · read-write · photos-traversal",
///  "milliseconds":37.5,"path":"/private/var/mobile/Containers/…","step":"grant",
///  "time":"2026-12-12T15:20:11.412+08:00"}
/// ```
///
/// Deliberately append-only and bounded: a run writes tens of lines, the file
/// is capped at 2 MB and drops its older half on rotation, and a write failure
/// is silent — a journal that cannot be written must never change a flash.
final class ChannelJournal: @unchecked Sendable {
    static let shared = ChannelJournal()

    /// One recorded step.
    struct Event: Codable, Equatable {
        var time: String
        var channel: String
        var step: String
        var path: String?
        var detail: String?
        var milliseconds: Double?
        var errno: Int?
        var extra: [String: String]?

        var line: String {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
            guard let data = try? encoder.encode(self),
                  let text = String(data: data, encoding: .utf8) else {
                return "{\"step\":\"\(step)\",\"channel\":\"\(channel)\"}"
            }
            return text
        }
    }

    /// Byte cap; the file keeps its newer half past this.
    static let defaultLimit = 2 * 1024 * 1024

    private let url: URL
    private let limit: Int
    private let lock = NSLock()
    private let formatter: ISO8601DateFormatter

    init(url: URL = AppPaths.channelJournal, limit: Int = ChannelJournal.defaultLimit) {
        self.url = url
        self.limit = limit
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        formatter.timeZone = TimeZone.current
        self.formatter = formatter
    }

    var fileURL: URL { url }

    // MARK: - Recording

    func record(channel: String, step: String, path: String? = nil,
                detail: String? = nil, milliseconds: Double? = nil,
                errno: Int32? = nil, extra: [String: String]? = nil) {
        let event = Event(time: formatter.string(from: Date()),
                          channel: channel,
                          step: step,
                          path: path,
                          detail: detail,
                          milliseconds: milliseconds.map { ($0 * 10).rounded() / 10 },
                          errno: errno.map { Int($0) },
                          extra: extra?.isEmpty == false ? extra : nil)
        append(event.line)
    }

    /// Mark the start of a run, with the facts that decide which channel it is.
    func beginRun(channel: String, selection: String, extra: [String: String] = [:]) {
        var merged = extra
        merged["selection"] = selection
        merged["app"] = "Drift \(AppVersion.marketing) (\(AppVersion.build))"
        merged["ios"] = "\(WorseQueryEscape.processVersion) (\(WorseQueryEscape.processBuildVersion))"
        record(channel: channel, step: "run.begin", extra: merged)
    }

    func endRun(channel: String, outcome: String, detail: String? = nil,
                milliseconds: Double? = nil) {
        record(channel: channel, step: "run.end", detail: detail,
               milliseconds: milliseconds, extra: ["outcome": outcome])
    }

    // MARK: - Storage

    private func append(_ line: String) {
        guard let data = (line + "\n").data(using: .utf8) else { return }
        lock.lock()
        defer { lock.unlock() }
        let manager = FileManager.default
        guard let handle = openHandle(manager) else { return }
        do {
            try handle.seekToEnd()
            try handle.write(contentsOf: data)
        } catch {
            // A journal that cannot be written never fails a run.
        }
        // Close before rotating: rotation rewrites the whole file, and doing
        // that under a live write descriptor would leave the handle pointing at
        // the bytes it just replaced.
        try? handle.close()
        rotateIfNeeded(manager)
    }

    private func openHandle(_ manager: FileManager) -> FileHandle? {
        if !manager.fileExists(atPath: url.path) {
            manager.createFile(atPath: url.path, contents: nil)
        }
        return try? FileHandle(forWritingTo: url)
    }

    /// Caller holds `lock` and has already closed its handle, so this can
    /// re-read and rewrite the file in place.
    private func rotateIfNeeded(_ manager: FileManager) {
        let size = ((try? manager.attributesOfItem(atPath: url.path))?[.size] as? NSNumber)?
            .intValue ?? 0
        guard size > limit else { return }
        guard let existing = try? Data(contentsOf: url) else { return }
        var kept = existing.suffix(limit / 2)
        if let newline = kept.firstIndex(of: 0x0A), newline + 1 < kept.count {
            kept = kept.suffix(from: newline + 1)
        }
        try? kept.write(to: url)
    }

    /// Flush is a no-op — every line is written immediately — but callers that
    /// package the file ask for it, and this keeps the name honest.
    func flush() {}
}

extension ChannelJournal {
    /// A plain-text view of the journal for the log list's "copy" action and
    /// for the diagnostics bundle when JSON is not what the reader wants.
    func tail(lines: Int = 60) -> String {
        guard let data = try? Data(contentsOf: url),
              let text = String(data: data, encoding: .utf8) else { return "" }
        let all = text.split(separator: "\n", omittingEmptySubsequences: true)
        guard all.count > lines else { return all.joined(separator: "\n") }
        return all.suffix(lines).joined(separator: "\n")
    }
}
