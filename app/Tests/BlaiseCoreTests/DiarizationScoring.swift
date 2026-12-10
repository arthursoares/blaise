import Foundation
@testable import BlaiseCore

// Diarization error rate against a reference timeline. Same definition as
// pyannote.metrics with `collar=0, skip_overlap=False`: no forgiveness around
// boundaries and overlapped speech is scored, so numbers are comparable with
// published strict-protocol results and cannot be flattered by dropping the
// hard parts. Scored on a 10 ms grid.

struct DiarizationScore: Codable, Equatable {
    /// Seconds of reference speech (overlapped speech counts once per speaker).
    var referenceSeconds: Double
    var missedSeconds: Double
    var falseAlarmSeconds: Double
    /// Speech detected but credited to the wrong person.
    var confusionSeconds: Double
    var referenceSpeakers: Int
    var hypothesisSpeakers: Int

    var der: Double { ratio(missedSeconds + falseAlarmSeconds + confusionSeconds) }
    var missed: Double { ratio(missedSeconds) }
    var falseAlarm: Double { ratio(falseAlarmSeconds) }
    var confusion: Double { ratio(confusionSeconds) }

    private func ratio(_ seconds: Double) -> Double {
        referenceSeconds > 0 ? seconds / referenceSeconds : 0
    }
}

enum DiarizationScorer {
    static let frameSeconds = 0.01

    static func score(
        reference: [DiarizedSegment], hypothesis: [DiarizedSegment], duration: Double
    ) -> DiarizationScore {
        let frames = Int((duration / frameSeconds).rounded())
        let (ref, refCount) = activity(reference, frames: frames)
        let (hyp, hypCount) = activity(hypothesis, frames: frames)

        var overlap = [[Int]](repeating: [Int](repeating: 0, count: refCount), count: hypCount)
        for frame in 0..<frames {
            for h in hyp[frame] { for r in ref[frame] { overlap[h][r] += 1 } }
        }
        let mapping = bestMapping(overlap, referenceCount: refCount)

        var total = 0, missed = 0, falseAlarm = 0, confusion = 0
        for frame in 0..<frames {
            let r = ref[frame], h = hyp[frame]
            let correct = h.filter { mapping[$0].map(r.contains) ?? false }.count
            total += r.count
            missed += max(0, r.count - h.count)
            falseAlarm += max(0, h.count - r.count)
            confusion += min(r.count, h.count) - correct
        }
        func seconds(_ count: Int) -> Double { Double(count) * frameSeconds }
        return DiarizationScore(
            referenceSeconds: seconds(total), missedSeconds: seconds(missed),
            falseAlarmSeconds: seconds(falseAlarm), confusionSeconds: seconds(confusion),
            referenceSpeakers: refCount, hypothesisSpeakers: hypCount)
    }

    /// Active speaker indices per frame; a speaker's own segments may overlap.
    private static func activity(
        _ segments: [DiarizedSegment], frames: Int
    ) -> (perFrame: [Set<Int>], speakers: Int) {
        var indices: [String: Int] = [:]
        var perFrame = [Set<Int>](repeating: [], count: frames)
        for segment in segments {
            let index = indices[segment.speakerLabel] ?? indices.count
            indices[segment.speakerLabel] = index
            let start = max(0, Int((segment.startSeconds / frameSeconds).rounded()))
            let end = min(frames, Int((segment.endSeconds / frameSeconds).rounded()))
            if start < end { for frame in start..<end { perFrame[frame].insert(index) } }
        }
        return (perFrame, indices.count)
    }

    /// One-to-one hypothesis→reference mapping with the greatest shared time
    /// (exact, by dynamic programming over the set of used reference speakers).
    private static func bestMapping(_ overlap: [[Int]], referenceCount: Int) -> [Int?] {
        precondition(referenceCount <= 16, "mapping is exponential in reference speakers")
        var best: [Int: (score: Int, mapping: [Int?])] = [0: (0, [])]
        for row in overlap {
            var next: [Int: (score: Int, mapping: [Int?])] = [:]
            func offer(_ used: Int, _ score: Int, _ mapping: [Int?]) {
                if let current = next[used], current.score >= score { return }
                next[used] = (score, mapping)
            }
            for (used, state) in best.sorted(by: { $0.key < $1.key }) {
                offer(used, state.score, state.mapping + [nil])
                for r in 0..<referenceCount where used & (1 << r) == 0 {
                    offer(used | (1 << r), state.score + row[r], state.mapping + [r])
                }
            }
            best = next
        }
        return best.min { ($1.value.score, $0.key) < ($0.value.score, $1.key) }!.value.mapping
    }
}

enum RTTM {
    /// `SPEAKER <file> <channel> <start> <duration> <NA> <NA> <speaker> …`
    static func parse(_ text: String) throws -> [DiarizedSegment] {
        struct Malformed: Error { let line: String }
        return try text.split(separator: "\n").compactMap { line in
            let fields = line.split(separator: " ", omittingEmptySubsequences: true)
            guard fields.first == "SPEAKER" else { return nil }
            guard fields.count >= 8, let start = Double(fields[3]), let length = Double(fields[4])
            else { throw Malformed(line: String(line)) }
            return DiarizedSegment(
                speakerLabel: String(fields[7]), startSeconds: start, endSeconds: start + length)
        }
    }
}
