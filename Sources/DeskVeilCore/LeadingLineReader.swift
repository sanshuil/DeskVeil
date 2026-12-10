import Foundation

/// Reads the leading records of a line-delimited transcript without ever cutting a record in half.
///
/// A byte-window read is not good enough here. Claude Code writes a compacted session's whole
/// replayed history into a *single* `user` record, so the first line of such a transcript is
/// routinely 100 KB — larger than any sane head window. Truncating at a fixed offset lands in the
/// middle of that record, every line in the buffer then fails to parse, and the caller silently
/// gets nothing back. Reading record by record means the first record always arrives whole.
public enum LeadingLineReader {
    /// - Parameters:
    ///   - url: The transcript file.
    ///   - maxBytes: Budget of *complete* lines to collect. The record that crosses the budget is
    ///     still returned whole, so asking for 64 KB can legitimately yield a 100 KB line.
    ///   - maxLineBytes: Safety valve for a file whose first record has no newline at all.
    /// - Returns: The leading records, each one a complete line, in file order.
    public static func leadingLines(
        url: URL,
        maxBytes: Int,
        maxLineBytes: Int = 1_000_000
    ) -> [String] {
        guard maxBytes > 0, let handle = try? FileHandle(forReadingFrom: url) else { return [] }
        defer { try? handle.close() }

        var lines: [String] = []
        var pending = Data()
        var consumed = 0
        var reachedEndOfFile = false

        while consumed < maxBytes {
            guard let chunk = try? handle.read(upToCount: 64 * 1024), !chunk.isEmpty else {
                reachedEndOfFile = true
                break
            }
            pending.append(chunk)

            while let newline = pending.firstIndex(of: 0x0A) {
                let lineData = pending.subdata(in: pending.startIndex..<newline)
                lines.append(String(decoding: lineData, as: UTF8.self))
                consumed += lineData.count + 1
                // Re-base so indices stay cheap; a retained slice would keep the whole buffer alive.
                pending = Data(pending[(newline + 1)...])
                if consumed >= maxBytes { return lines }
            }

            if pending.count > maxLineBytes { return lines }
        }

        // A transcript whose last record is not newline-terminated still has that record.
        if reachedEndOfFile, !pending.isEmpty, consumed < maxBytes {
            lines.append(String(decoding: pending, as: UTF8.self))
        }
        return lines
    }
}
