import Foundation
import Testing
@testable import BlaiseCore

// Measures the shipping diarizer against recordings whose true speakers are
// known. Two parts: always-on unit tests for the scorer, and an opt-in
// benchmark (real models, real audio) that prints one line per recording.
//
//   BLAISE_DIARIZATION_EVAL=1     run the benchmark
//   BLAISE_DIARIZATION_CORPUS=…   directory of <name>.wav (16 kHz mono) +
//                                 <name>.rttm pairs; default: the ICSI clip.
//                                 With <name>.words too, Parakeet transcribes
//                                 the recording and every word is checked for
//                                 who said it.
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

@Suite struct WordAttributionScorerTests {
    private let reference = [
        ReferenceWord(speaker: "ana", start: 0, end: 0.4, text: "Good"),
        ReferenceWord(speaker: "ana", start: 0.5, end: 0.9, text: "morning,"),
        ReferenceWord(speaker: "bo", start: 1, end: 1.4, text: "Hi"),
        ReferenceWord(speaker: "bo", start: 1.5, end: 1.9, text: "there"),
    ]
    private func asr(_ words: [(String, Double)], text: String? = nil) -> [ASRSegment] {
        [ASRSegment(
            startSeconds: 0, endSeconds: 10, text: text ?? words.map(\.0).joined(separator: " "),
            words: words.map { ASRWord(word: $0.0, startSeconds: $0.1, endSeconds: $0.1 + 0.4) })]
    }
    private func turns(_ rows: [(String, String)]) -> [TranscriptSegment] {
        rows.enumerated().map { index, row in
            TranscriptSegment(
                meetingID: "m", ord: index, startSeconds: Double(index),
                endSeconds: Double(index) + 1, speakerLabel: row.0, text: row.1)
        }
    }
    private let spoken = [("good", 0.0), ("morning", 0.5), ("hi", 1.0), ("there", 1.5)]

    @Test func creditsEachWordToItsSpeakerWhateverTheLabels() throws {
        let score = try WordAttributionScorer.score(
            asr: asr(spoken), transcript: turns([("S1", "good morning"), ("S0", "hi there")]),
            reference: reference)
        #expect(score == WordAttributionScore(
            scoredWords: 4, correct: 4, wrong: 0, unattributed: 0))
    }

    @Test func separatesWrongFromUnattributed() throws {
        let score = try WordAttributionScorer.score(
            asr: asr(spoken),
            transcript: turns([
                ("S0", "good morning hi"), (TranscriptSegment.unattributed, "there"),
            ]),
            reference: reference)
        #expect(score == WordAttributionScore(
            scoredWords: 4, correct: 2, wrong: 1, unattributed: 1))
    }

    @Test func skipsMisheardDistantAndUntimedWords() throws {
        let heard = [("good", 0.0), ("mourning", 0.5), ("hi", 7.0), ("there", 1.5)]
        let score = try WordAttributionScorer.score(
            asr: asr(heard, text: "good mourning untimed hi there"),
            transcript: turns([("S0", "good mourning hi"), ("S1", "there")]),
            reference: reference)
        #expect(score.scoredWords == 2)
        #expect(score.correct == 2)
    }

    @Test func rejectsATranscriptOfSomethingElse() {
        #expect(throws: (any Error).self) {
            try WordAttributionScorer.score(
                asr: asr(spoken), transcript: turns([("S0", "entirely different")]),
                reference: reference)
        }
    }

    @Test func parsesReferenceLines() throws {
        #expect(try ReferenceWord.parse("ana 0 0.4 Good\n") == [reference[0]])
        #expect(throws: (any Error).self) { try ReferenceWord.parse("ana Good") }
    }
}

@Suite(.serialized) struct DiarizationEvalTests {
    private struct Row: Codable {
        var recording: String
        var score: DiarizationScore
        /// Present when the corpus has reference words for the recording.
        var words: WordAttributionScore?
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

        let (diarizer, parakeet) = try await makeEngines(
            modelsParent: environment["BLAISE_DIARIZATION_MODELS"])
        try await diarizer.prepare()

        var rows: [Row] = []
        for wav in recordings {
            let name = wav.deletingPathExtension().lastPathComponent
            let reference = try RTTM.parse(
                String(
                    contentsOf: wav.deletingPathExtension().appendingPathExtension("rttm"),
                    encoding: .utf8))
            let duration = try WAVHeader.read(at: wav).duration
            let started = Date()
            let first = try await diarizer.diarize(audioURL: wav)
            let seconds = Date().timeIntervalSince(started)
            let second = try await diarizer.diarize(audioURL: wav)
            let score = DiarizationScorer.score(
                reference: reference, hypothesis: first.segments, duration: duration)
            let spoken = wav.deletingPathExtension().appendingPathExtension("words")
            var words: WordAttributionScore?
            if FileManager.default.fileExists(atPath: spoken.path) {
                let asr = try await parakeet.transcribe(ASRRequest(audioURL: wav)).segments
                words = try WordAttributionScorer.score(
                    asr: asr,
                    transcript: SpeakerMerger.merge(
                        asr: asr, diarization: first.segments, meetingID: name).segments,
                    reference: ReferenceWord.parse(String(contentsOf: spoken, encoding: .utf8)))
            }
            rows.append(
                Row(
                    recording: name, score: score, words: words, seconds: seconds,
                    repeatable: first == second))
            func percent(_ value: Double) -> String { String(format: "%5.1f%%", value * 100) }
            print(
                "[diarization-eval] \(name)"
                    + " DER=\(percent(score.der)) confusion=\(percent(score.confusion))"
                    + " miss=\(percent(score.missed)) fa=\(percent(score.falseAlarm))"
                    + " speakers=\(score.hypothesisSpeakers)/\(score.referenceSpeakers)"
                    + " repeatable=\(first == second) \(String(format: "%.1f", seconds))s"
                    + (words.map {
                        " | words right=\(percent($0.accuracy)) wrong=\(percent($0.wrongShare))"
                            + " nobody=\(percent($0.unattributedShare)) of \($0.scoredWords)"
                    } ?? ""))
        }
        if let out = environment["BLAISE_DIARIZATION_OUT"] {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            try encoder.encode(rows).write(to: URL(fileURLWithPath: out))
        }
    }

    private func makeEngines(
        modelsParent: String?
    ) async throws -> (FluidAudioDiarizer, FluidAudioParakeetEngine) {
        let dataRoot = try makeTempRoot()
        let settings = SettingsStore(database: try BlaiseDatabase(rootURL: dataRoot))
        let parent = modelsParent
            ?? FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent("Library/Application Support/FluidAudio/Models").path
        func configuration(
            _ id: String, _ key: String, _ descriptors: [EngineConfigDescriptor]
        ) async throws -> EngineConfiguration {
            try await settings.set("engine.\(id).\(key)", to: parent)
            return EngineConfiguration(
                engineID: id, descriptors: descriptors, settings: settings,
                secrets: InMemorySecretStore())
        }
        return (
            FluidAudioDiarizer(
                configuration: try await configuration(
                    FluidAudioDiarizer.diarizerID, FluidAudioDiarizer.modelsPathKey,
                    FluidAudioDiarizer.descriptors),
                dataRoot: dataRoot),
            FluidAudioParakeetEngine(
                configuration: try await configuration(
                    FluidAudioParakeetEngine.engineID, FluidAudioParakeetEngine.modelsPathKey,
                    FluidAudioParakeetEngine.descriptors),
                dataRoot: dataRoot)
        )
    }
}
