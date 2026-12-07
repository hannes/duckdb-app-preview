// The one place the app chooses who answers (`AskServices.forApp`, AskPieces.swift): the
// local model through the bundled helper (AssistantLlama) when the helper is in the build.
import Assistant
import AssistantLlama
import DuckDBEngine
import Foundation
import Workbench

extension AskServices {
    /// The bundled documentation pack, searched on a private read-only instance of an
    /// engine of its own (never the person's database); `nil` when the build has none.
    static func documentation(environment: [String: String] = ProcessInfo.processInfo.environment) -> KnowledgeSource? {
        guard let file = LlamaRuntime.docsPack(environment: environment), let engine = try? LocalEngine() else { return nil }
        return KnowledgePack(engine: engine, file: file)
    }

    /// The app is quitting: downloads of models stop where they are, without a wait (their
    /// partial files are taken up at the next launch). Touches no runtime that was never made.
    static func stopDownloadsForExit() { LlamaDownloads.cancelAllForExit() }

    /// A preview build ("DuckDB Preview", bundle id ending in .preview).
    static var isPreview: Bool { Bundle.main.bundleIdentifier?.hasSuffix(".preview") ?? false }

    /// The real assistant and the real list of models; `nil` when the build has no helper
    /// (then there is no Ask surface, as before). Never while pictures are drawn.
    ///
    /// A preview build that finds no model file on this Mac shows the scripted stand-in
    /// instead, so that the surface can be looked at; a release never does that: without a
    /// model it offers the download of the one for this Mac, and the list of models, where a
    /// GGUF file can be imported too.
    static func local() -> AskServices? {
        guard !CommandLine.arguments.contains(Shots.argument) else { return nil }
        let runtime = LlamaRuntime.make(home: Surroundings.home)
        if isPreview, !(runtime?.library.hasReadyModel ?? false) { return mock(MockAssistant.demo(pace: 0.02)) }
        guard let runtime else { return nil }
        // The agent loop is what answers. `defaults write <bundle id> AskAgent -bool NO` goes back to the
        // fixed pipeline (one statement, bound and repaired, no exploring).
        runtime.assistant.usesAgent = UserDefaults.standard.object(forKey: "AskAgent") as? Bool ?? true
        return AskServices(assistant: runtime.assistant, library: runtime.library, knowledge: documentation())
    }
}
