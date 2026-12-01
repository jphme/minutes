import Foundation

/// Removes loudspeaker echo from the live transcript.
///
/// When the other side plays through speakers (or a headset leaks), the microphone hears them too, and the live
/// transcriber turns that into a "Me" line repeating what "Them" just said. A microphone utterance often mixes
/// both: the echo of the remote speaker's last sentence followed by the user's answer, because the voice detector
/// does not split at the hand-over. The final pass drops echo per segment after re-segmenting by pauses
/// (`FinalTranscriber.removeEcho`); live segments are too coarse for that, so this filter works per word: it
/// removes runs of microphone words that repeat system-audio words spoken at the same time, and keeps the rest.
public enum LiveEchoFilter {
    /// How much later than its original an echoed word may start. Echo itself is ~0.1 s late; word timings of two
    /// recognitions of the same speech drift a little (measured: +0.1 to +0.4 s). A tight window matters: short
    /// words ("ja", "ich") occur on both sides all the time, and a wide window matched the user's own answer.
    static let lagRange = -0.6...1.0
    /// Segments farther apart than this cannot share an echo.
    static let maxLag = 1.5
    /// A run of microphone words counts as echo once it holds this many words matching the remote side.
    static let minRunMatches = 3
    /// Unmatched words allowed inside an echo run (the two recognitions differ: "Worst-Case-Szenarien vorstellen"
    /// on one side, "Worst Cases sagen" on the other).
    static let maxGap = 2

    /// Microphone segments with echoed words removed (and dropped when nothing of the user remains); system-audio
    /// segments unchanged. Input and output are in time order.
    public static func filter(_ segments: [TranscriptSegment]) -> [TranscriptSegment] {
        let them = segments.filter { $0.channel == .them }.sorted { $0.start < $1.start }
        guard !them.isEmpty else { return segments }
        return segments.compactMap { $0.channel == .me ? strip($0, window: window(around: $0, in: them)) : $0 }
    }

    /// System-audio segments that can hold the original of an echo in `segment`. `them` is sorted by start.
    static func window(around segment: TranscriptSegment, in them: [TranscriptSegment]) -> ArraySlice<TranscriptSegment> {
        // Live segments are at most 28 s long, so nothing starting earlier than this can reach the segment.
        let from = segment.start - maxLag - 30
        var lo = 0
        var hi = them.count
        while lo < hi {
            let mid = (lo + hi) / 2
            if them[mid].start < from { lo = mid + 1 } else { hi = mid }
        }
        var end = lo
        while end < them.count, them[end].start <= segment.end + maxLag { end += 1 }
        return them[lo..<end]
    }

    /// The microphone segment without echoed words, or nil if it was all echo.
    static func strip(_ segment: TranscriptSegment, window: ArraySlice<TranscriptSegment>) -> TranscriptSegment? {
        let near = window.filter { $0.end >= segment.start - maxLag && $0.start <= segment.end + maxLag }
        guard !near.isEmpty else { return segment }
        guard let words = segment.words, !words.isEmpty else {
            // Segments without word timings (not written by the live transcriber): decide for the whole line.
            return FinalTranscriber.removeEcho(me: [segment], them: Array(near)).first
        }
        let theirs = near.flatMap { seg in seg.words ?? approximateWords(seg) }
            .map { (tokens: tokens($0.text), start: $0.start, end: $0.end) }

        let matched = words.map { word -> Bool in
            let mine = tokens(word.text)
            guard !mine.isEmpty else { return false }
            return theirs.contains { other in
                lagRange.contains(word.start - other.start)
                    && mine.contains { token in other.tokens.contains { similar(token, $0) } }
            }
        }

        var echo = [Bool](repeating: false, count: words.count)
        var i = 0
        while i < words.count {
            guard matched[i] else { i += 1; continue }
            // Grow a run from this match while the next match is at most `maxGap` words away.
            var last = i
            var count = 1
            var j = i + 1
            while j < words.count, j - last - 1 <= maxGap {
                if matched[j] { last = j; count += 1 }
                j += 1
            }
            if count >= minRunMatches || (count == words.count) {
                for k in i...last { echo[k] = true }
                // Up to two words at the edges of the run that the two recognitions heard differently, spoken
                // inside a remote word, are echo too.
                var k = last + 1
                while k < words.count, k <= last + 2, !matched[k], insideRemote(words[k], theirs) { echo[k] = true; k += 1 }
                k = i - 1
                while k >= 0, k >= i - 2, !echo[k], !matched[k], insideRemote(words[k], theirs) { echo[k] = true; k -= 1 }
            }
            i = last + 1
        }

        guard echo.contains(true) else { return segment }
        let kept = zip(words, echo).filter { !$0.1 }.map(\.0)
        // A single leftover word next to removed echo is almost always a fragment of it.
        guard kept.count >= 2, let first = kept.first, let lastWord = kept.last else { return nil }
        var out = segment
        out.words = kept
        out.text = kept.map(\.text).joined(separator: " ")
        out.start = first.start
        out.end = lastWord.end
        return out
    }

    /// The word starts while a remote word is being spoken, allowing for the echo lag.
    private static func insideRemote(_ word: AsrWord, _ theirs: [(tokens: [String], start: Double, end: Double)]) -> Bool {
        theirs.contains { $0.start - 0.1 <= word.start && word.start <= $0.end + 0.4 }
    }

    /// Lowercased alphanumeric parts: "Worst-Case-Szenarien," → ["worst", "case", "szenarien"].
    static func tokens(_ text: String) -> [String] { FinalTranscriber.normalizedWords(text) }

    /// Equal, or one a prefix of the other for words of four letters or more ("case"/"cases", "verkauf"/"verkauft").
    static func similar(_ a: String, _ b: String) -> Bool {
        if a == b { return true }
        guard min(a.count, b.count) >= 4 else { return false }
        return a.hasPrefix(b) || b.hasPrefix(a)
    }

    /// Spreads a segment's words evenly over its time span (for segments stored without word timings).
    private static func approximateWords(_ segment: TranscriptSegment) -> [AsrWord] {
        let parts = segment.text.split(separator: " ").map(String.init)
        guard !parts.isEmpty else { return [] }
        let step = max(segment.end - segment.start, 0.1) / Double(parts.count)
        return parts.enumerated().map { i, text in
            AsrWord(text: text, start: segment.start + Double(i) * step, end: segment.start + Double(i + 1) * step, confidence: 1)
        }
    }
}

/// `LiveEchoFilter` for a transcript that changes several times a second: each microphone segment is filtered
/// again only when it or the system-audio segments around it changed. Not thread-safe; use from one actor.
public final class LiveEchoCache {
    private var entries: [UUID: (key: Int, result: TranscriptSegment?)] = [:]

    public init() {}

    public func reset() { entries.removeAll() }

    public func filter(_ segments: [TranscriptSegment]) -> [TranscriptSegment] {
        let them = segments.filter { $0.channel == .them }.sorted { $0.start < $1.start }
        guard !them.isEmpty else { return segments }
        var seen = Set<UUID>()
        let out = segments.compactMap { seg -> TranscriptSegment? in
            guard seg.channel == .me else { return seg }
            seen.insert(seg.id)
            let window = LiveEchoFilter.window(around: seg, in: them)
            var hasher = Hasher()
            hasher.combine(seg.text)
            hasher.combine(seg.start)
            for other in window {
                hasher.combine(other.id)
                hasher.combine(other.text)
            }
            let key = hasher.finalize()
            if let hit = entries[seg.id], hit.key == key { return hit.result }
            let result = LiveEchoFilter.strip(seg, window: window)
            entries[seg.id] = (key, result)
            return result
        }
        if entries.count > seen.count { entries = entries.filter { seen.contains($0.key) } }
        return out
    }
}
