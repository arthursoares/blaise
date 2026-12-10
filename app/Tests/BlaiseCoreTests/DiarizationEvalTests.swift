import Foundation
import Testing
@testable import BlaiseCore

// Measures the shipping diarizer against recordings whose true speakers are
// known. Two parts: always-on unit tests for the scorer, and an opt-in
// benchmark (real models, real audio) that prints one line per recording and
// speaker-count hint.
//
//   BLAISE_DIARIZATION_EVAL=1     run the benchmark
//   BLAISE_DIARIZATION_CORPUS=…   directory of <name>.wav (16 kHz mono) +
//                                 <name>.rttm pairs; default: the ICSI clip.
//                                 scripts/diarization_corpus.py builds one
//   BLAISE_DIARIZATION_MODELS=…   model cache parent directory
//   BLAISE_DIARIZATION_OUT=…      also write the results as JSON

private func seg(_ label: String, _ start: Double, _ end: Double) -> DiarizedSegment {
    DiarizedSegment(speakerLabel: label, startSeconds: start, endSeconds: end)
}

@Suite struct DiarizationScorerTests {
    private let reference = [seg("ana", 0, 6), seg("bo", 6, 10)]

    @Test func perfectMatchScoresZeroWhateverTheLabels() {
        let score = DiarizationScorer.score(
            reference: reference, hypothesis: [seg("S1", 0, 6), seg("S0", 6, 10)], duration: 12)
        #expect(score.der == 0)
        #expect(score.referenceSeconds == 10)
    }

    @Test func collapsedSpeakersAreConfusionNotMiss() {
        let score = DiarizationScorer.score(
            reference: reference, hypothesis: [seg("S0", 0, 10)], duration: 12)
        #expect(score.confusionSeconds == 4)
        #expect(score.missedSeconds == 0)
        #expect(score.der == 0.4)
        #expect(score.hypothesisSpeakers == 1)
    }

    @Test func splitSpeakerKeepsOnlyItsLargestPart() {
        let score = DiarizationScorer.score(
            reference: [seg("ana", 0, 10)],
            hypothesis: [seg("S0", 0, 7), seg("S1", 7, 10)], duration: 10)
        #expect(score.confusionSeconds == 3)
    }

    @Test func missedSpeechAndFalseAlarmAreSeparate() {
        let score = DiarizationScorer.score(
            reference: reference, hypothesis: [seg("S0", 1, 6), seg("S1", 6, 12)], duration: 12)
        #expect(score.missedSeconds == 1)
        #expect(score.falseAlarmSeconds == 2)
        #expect(score.confusionSeconds == 0)
    }

    @Test func overlapCountsEverySpeaker() {
        let score = DiarizationScorer.score(
            reference: [seg("ana", 0, 10), seg("bo", 4, 6)],
            hypothesis: [seg("S0", 0, 10)], duration: 10)
        #expect(score.referenceSeconds == 12)
        #expect(score.missedSeconds == 2)
        #expect(score.confusionSeconds == 0)
    }

    /// Greedy matching would take S0→ana (6 s) and strand S1; the optimum is 5 + 5.
    @Test func mappingIsGloballyOptimal() {
        let score = DiarizationScorer.score(
            reference: [seg("ana", 0, 11), seg("bo", 11, 16)],
            hypothesis: [seg("S0", 0, 6), seg("S1", 6, 11), seg("S0", 11, 16)], duration: 16)
        #expect(score.confusionSeconds == 6)
    }

    @Test func emptyHypothesisIsAllMiss() {
        let score = DiarizationScorer.score(reference: reference, hypothesis: [], duration: 12)
        #expect(score.der == 1)
        #expect(score.missed == 1)
    }

    @Test func rttmParsesSpeakerLinesOnly() throws {
        let parsed = try RTTM.parse(
            "SPKR-INFO x 1 <NA>\nSPEAKER x 1 1.5 2.25 <NA> <NA> ana <NA> <NA>\n")
        #expect(parsed == [seg("ana", 1.5, 3.75)])
        #expect(throws: (any Error).self) { try RTTM.parse("SPEAKER x 1 oops") }
    }
}

@Suite(.serialized) struct DiarizationEvalTests {
    private struct Row: Codable {
        var recording: String
        var hint: String
        var expectedSpeakerCount: Int?
        var score: DiarizationScore
        var seconds: Double
        /// The same input scored identically on a second run.
        var repeatable: Bool
    }

    @Test(.timeLimit(.minutes(120)))
    func benchmark() async throws {
        let environment = ProcessInfo.processInfo.environment
        guard environment["BLAISE_DIARIZATION_EVAL"] == "1" else {
            recordTestSkip(
                "diarizationBenchmark", reason: "opt-in: set BLAISE_DIARIZATION_EVAL=1")
            return
        }
        let corpus = environment["BLAISE_DIARIZATION_CORPUS"]
            .map { URL(fileURLWithPath: $0, isDirectory: true) }
            ?? VocabFixtures.fixture("icsi_sample")
        let recordings = try FileManager.default
            .contentsOfDirectory(at: corpus, includingPropertiesForKeys: nil)
            .filter {
                $0.pathExtension == "wav"
                    && FileManager.default.fileExists(
                        atPath: $0.deletingPathExtension().appendingPathExtension("rttm").path)
            }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
        try #require(!recordings.isEmpty, "no <name>.wav + <name>.rttm pairs in \(corpus.path)")

        let diarizer = try await makeDiarizer(modelsParent: environment["BLAISE_DIARIZATION_MODELS"])
        try await diarizer.prepare()

        var rows: [Row] = []
        for wav in recordings {
            let name = wav.deletingPathExtension().lastPathComponent
            let reference = try RTTM.parse(
                String(
                    contentsOf: wav.deletingPathExtension().appendingPathExtension("rttm"),
                    encoding: .utf8))
            let duration = try WAVHeader.read(at: wav).duration
            let truth = Set(reference.map(\.speakerLabel)).count
            // What the pipeline really passes: nothing (no attendees), the right
            // count, or an invite list that overcounts / undercounts the voices.
            var hints: [(String, Int?)] = [
                ("none", nil), ("exact", truth), ("over+3", truth + 3),
            ]
            if truth > 1 { hints.append(("under-1", truth - 1)) }
            for (hint, expected) in hints {
                let started = Date()
                let first = try await diarizer.diarize(
                    audioURL: wav, expectedSpeakerCount: expected)
                let seconds = Date().timeIntervalSince(started)
                let second = try await diarizer.diarize(
                    audioURL: wav, expectedSpeakerCount: expected)
                let score = DiarizationScorer.score(
                    reference: reference, hypothesis: first.segments, duration: duration)
                rows.append(
                    Row(
                        recording: name, hint: hint, expectedSpeakerCount: expected, score: score,
                        seconds: seconds, repeatable: first == second))
                func percent(_ value: Double) -> String { String(format: "%5.1f%%", value * 100) }
                print(
                    "[diarization-eval] \(name) hint=\(hint)"
                        + " DER=\(percent(score.der)) confusion=\(percent(score.confusion))"
                        + " miss=\(percent(score.missed)) fa=\(percent(score.falseAlarm))"
                        + " speakers=\(score.hypothesisSpeakers)/\(score.referenceSpeakers)"
                        + " repeatable=\(first == second) \(String(format: "%.1f", seconds))s")
            }
        }
        if let out = environment["BLAISE_DIARIZATION_OUT"] {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            try encoder.encode(rows).write(to: URL(fileURLWithPath: out))
        }
    }

    private func makeDiarizer(modelsParent: String?) async throws -> FluidAudioDiarizer {
        let dataRoot = try makeTempRoot()
        let settings = SettingsStore(database: try BlaiseDatabase(rootURL: dataRoot))
        let parent = modelsParent
            ?? FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent("Library/Application Support/FluidAudio/Models").path
        try await settings.set(
            "engine.\(FluidAudioDiarizer.diarizerID).\(FluidAudioDiarizer.modelsPathKey)",
            to: parent)
        return FluidAudioDiarizer(
            configuration: EngineConfiguration(
                engineID: FluidAudioDiarizer.diarizerID,
                descriptors: FluidAudioDiarizer.descriptors,
                settings: settings, secrets: InMemorySecretStore()),
            dataRoot: dataRoot)
    }
}
