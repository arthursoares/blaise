import Foundation
@testable import BlaiseCore

// Who-said-it accuracy of the finished transcript: of the words speech
// recognition got right, how many carry the person who really said them. DER
// scores the diarizer's timeline; this scores what a reader sees, after the
// merge has assigned words to voices.

struct ReferenceWord: Equatable {
    var speaker: String
    var start: Double
    var end: Double
    var text: String

    /// One word per line: `<speaker> <start> <duration> <word>`.
    static func parse(_ text: String) throws -> [ReferenceWord] {
        struct Malformed: Error { let line: String }
        return try text.split(separator: "\n").map { line in
            let fields = line.split(separator: " ", maxSplits: 3)
            guard fields.count == 4, let start = Double(fields[1]), let length = Double(fields[2])
            else { throw Malformed(line: String(line)) }
            return ReferenceWord(
                speaker: String(fields[0]), start: start, end: start + length,
                text: String(fields[3]))
        }
    }
}

struct WordAttributionScore: Codable, Equatable {
    /// Transcribed words that match a reference word said at that moment.
    var scoredWords: Int
    var correct: Int
    /// Credited to somebody else.
    var wrong: Int
    /// Credited to nobody.
    var unattributed: Int

    var accuracy: Double { share(correct) }
    var wrongShare: Double { share(wrong) }
    var unattributedShare: Double { share(unattributed) }
    private func share(_ n: Int) -> Double { scoredWords > 0 ? Double(n) / Double(scoredWords) : 0 }
}

enum WordAttributionScorer {
    /// How far apart the two clocks may put the same word.
    static let toleranceSeconds = 0.5

    /// `transcript` is the merge's output for `asr`. The merge keeps the words
    /// and their order, except that splitting a segment drops a word the
    /// normalizer stripped of its timing; the walk below steps over those.
    static func score(
        asr: [ASRSegment], transcript: [TranscriptSegment], reference: [ReferenceWord]
    ) throws -> WordAttributionScore {
        struct Misaligned: Error { let word: String }
        // A word the normalizer stripped of its timing is still in the text: it
        // keeps its place in line with no time, and is not scored.
        let timed = asr.flatMap { segment in
            var remaining = (segment.words ?? []).flatMap { word in
                word.word.split(whereSeparator: \.isWhitespace).map {
                    (text: $0, middle: (word.startSeconds + word.endSeconds) / 2)
                }
            }[...]
            return segment.text.split(whereSeparator: \.isWhitespace).map { token in
                guard let next = remaining.first, next.text == token else {
                    return (text: token, middle: Double?.none)
                }
                remaining = remaining.dropFirst()
                return (text: token, middle: next.middle)
            }
        }
        var words: [(text: Substring, middle: Double?, label: String)] = []
        var cursor = 0
        for segment in transcript {
            for token in segment.text.split(whereSeparator: \.isWhitespace) {
                while cursor < timed.count, timed[cursor].text != token {
                    guard timed[cursor].middle == nil else { throw Misaligned(word: String(token)) }
                    cursor += 1
                }
                guard cursor < timed.count else { throw Misaligned(word: String(token)) }
                words.append((token, timed[cursor].middle, segment.speakerLabel))
                cursor += 1
            }
        }

        // Each spoken word is claimed once, by the nearest transcribed match.
        let sorted = reference.sorted { $0.start < $1.start }
        let keys = sorted.map { key($0.text) }
        var candidates: [(distance: Double, hypothesis: Int, reference: Int)] = []
        var low = 0
        for (h, word) in words.enumerated() {
            let wanted = key(word.text)
            guard !wanted.isEmpty, let middle = word.middle else { continue }
            while low < sorted.count, sorted[low].start < middle - 10 { low += 1 }
            var r = low
            while r < sorted.count, sorted[r].start <= middle + toleranceSeconds {
                let distance = max(sorted[r].start - middle, middle - sorted[r].end, 0)
                if distance <= toleranceSeconds, keys[r] == wanted {
                    candidates.append((distance, h, r))
                }
                r += 1
            }
        }
        var claimedHypothesis = Set<Int>(), claimedReference = Set<Int>()
        var pairs: [(label: String, speaker: String)] = []
        for c in candidates.sorted(by: {
            ($0.distance, $0.hypothesis, $0.reference) < ($1.distance, $1.hypothesis, $1.reference)
        }) where !claimedHypothesis.contains(c.hypothesis) && !claimedReference.contains(c.reference) {
            claimedHypothesis.insert(c.hypothesis)
            claimedReference.insert(c.reference)
            pairs.append((words[c.hypothesis].label, sorted[c.reference].speaker))
        }

        let attributed = pairs.filter { $0.label != TranscriptSegment.unattributed }
        let voices = Array(Set(attributed.map(\.label))).sorted()
        let speakers = Array(Set(reference.map(\.speaker))).sorted()
        var shared = [[Int]](repeating: [Int](repeating: 0, count: speakers.count), count: voices.count)
        for pair in attributed {
            shared[voices.firstIndex(of: pair.label)!][speakers.firstIndex(of: pair.speaker)!] += 1
        }
        let mapping = DiarizationScorer.bestMapping(shared, referenceCount: speakers.count)
        let correct = zip(shared, mapping).reduce(0) { sum, row in
            sum + (row.1.map { row.0[$0] } ?? 0)
        }
        return WordAttributionScore(
            scoredWords: pairs.count, correct: correct, wrong: attributed.count - correct,
            unattributed: pairs.count - attributed.count)
    }

    private static func key(_ text: some StringProtocol) -> String {
        String(text.lowercased().filter { $0.isLetter || $0.isNumber })
    }
}
