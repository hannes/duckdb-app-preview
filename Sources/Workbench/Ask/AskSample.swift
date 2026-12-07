// Data that comes with the app, to try it without data of one's own: the start page of a
// conversation offers it ("Try it with the Palmer penguins") when it is in the bundle. Its
// files are read where they are (the bundle is never written to): they are looked into as
// files that were dropped are, and the questions to go on with are the sample's own, which
// are known to have good answers on it.
import Foundation

public struct AskSample: Equatable, Sendable {
    /// "the Palmer penguins".
    public var name: String
    /// What the line on the start page says when the pointer rests on it.
    public var about: String
    public var files: [URL]
    /// The questions under the first look, in place of the ones a model offers.
    public var questions: [String]

    public init(name: String, about: String, files: [URL], questions: [String]) {
        self.name = name
        self.about = about
        self.files = files
        self.questions = questions
    }

    public var title: String { "Try it with \(name)" }

    public static let penguinFiles = ["penguins.parquet", "penguins_raw.parquet"]
    public static let penguinQuestions = ["Which species is the heaviest?", "How do bill length and bill depth relate, per species?", "How many penguins were measured per island and year?"]

    /// The Palmer penguins (scripts/build-demo-data.sh; ThirdParty/palmerpenguins/NOTICE.md):
    /// in `Demo/penguins` of the bundle's resources, or in the folder DUCKDB_APP_DEMO_DATA
    /// names (a development build). `nil` when a file of it is missing: nothing is offered.
    public static func penguins(resources: URL?, environment: [String: String] = ProcessInfo.processInfo.environment) -> AskSample? {
        let folders = [environment["DUCKDB_APP_DEMO_DATA"].flatMap { $0.isEmpty ? nil : URL(fileURLWithPath: $0, isDirectory: true) },
                       resources?.appendingPathComponent("Demo/penguins", isDirectory: true)].compactMap { $0 }
        for folder in folders {
            let files = penguinFiles.map { folder.appendingPathComponent($0) }
            var isDirectory: ObjCBool = false
            guard files.allSatisfy({ FileManager.default.fileExists(atPath: $0.path, isDirectory: &isDirectory) && !isDirectory.boolValue }) else { continue }
            return AskSample(name: "the Palmer penguins",
                             about: "344 penguins of three species, measured at Palmer Station, Antarctica, 2007 to 2009. The data comes with \(AppNameForAsk.name): nothing is downloaded.",
                             files: files, questions: penguinQuestions)
        }
        return nil
    }
}

public extension AskConversationModel {
    /// The sample is looked into, as its files would be had they been dropped; the turn's
    /// questions to go on with are the sample's. `nil` when a file of it is not there (any
    /// more), and while a turn runs (then it waits its turn, as a drop does).
    @discardableResult
    func trySample(_ sample: AskSample) -> UUID? {
        let paths = sample.files.map { $0.standardizedFileURL.path }
        guard !paths.isEmpty, paths.allSatisfy({ FileManager.default.fileExists(atPath: $0) }) else { return nil }
        sampleQuestions[paths] = sample.questions
        return investigate(sample.files)
    }

    /// At the end of a turn about a sample: its own questions, whatever the model offered.
    internal func takeSampleQuestions(_ turn: inout AskTurn) {
        guard let dropped = turn.dropped, let questions = sampleQuestions[dropped], turn.state == .finished, !questions.isEmpty else { return }
        turn.suggestions = questions
    }
}
