// Where the runtime's parts are, and the one call that puts them together.
//
//   the helper        Contents/Helpers/llama-server of the app; `DUCKDB_APP_LLAMA_SERVER`;
//                     in a checkout, build/llama/out/universal/llama-server (scripts/build-llama.sh)
//   the cheat-sheet   Contents/Resources/Assistant/duckdb-cheatsheet.md of the app;
//                     `DUCKDB_APP_ASSISTANT_RESOURCES` (a folder); in a checkout, Resources/Assistant
//   the models        <home>/Library/Application Support/DuckDB/Models (the app's own folder),
//                     and for development, read only: `DUCKDB_APP_MODELS_DIR` (a folder),
//                     `DUCKDB_APP_MODEL_PATH` (one file), and the folder the app's Info.plist
//                     names under `AssistantDevelopmentModels` (a preview build's way to find
//                     model files that are on this Mac already; a release has no such key)
//   the layers        how many of the model's layers the helper puts on the GPU: all of them,
//                     unless `DUCKDB_APP_GPU_LAYERS` says a number (0: none, the processor only)
//   what is written   the helper's pid file, in <home>/Library/Application Support/DuckDB/Assistant;
//                     `DUCKDB_APP_CACHE_DIR` (a folder) instead, when set
//
// Not on a Mac (Linux: `duckdb-ask`, scripts/build-linux.sh) there is no bundle and no
// ~/Library. The helper and the folder `Assistant` (cheat-sheet, documentation pack) are
// looked for beside the program (build/linux/duckdb-ask is put together that way), after
// the environment and before a checkout's build/llama/out/linux-x86_64; the models are in
// $XDG_DATA_HOME/duckdb-app/Models (~/.local/share/duckdb-app/Models), what is written goes to
// $XDG_CACHE_HOME/duckdb-app (~/.cache/duckdb-app).
import Assistant
import Foundation

public struct LlamaRuntime {
    public var assistant: LlamaAssistant
    public var library: LlamaModelLibrary

    public static let helperName = "llama-server"
    public static let cheatSheetName = "duckdb-cheatsheet.md"
    public static let developmentModelsKey = "AssistantDevelopmentModels"

    /// The checkout this file is in, when it is still there. Development builds only: a
    /// release build has no path of the machine it was built on in it.
    static var checkout: URL? {
        #if DEBUG
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        return FileManager.default.fileExists(atPath: root.appendingPathComponent("Package.swift").path) ? root : nil
        #else
        return nil
        #endif
    }

    /// Not on a Mac: the folder the program itself is in (links resolved).
    static var besideProgram: URL? {
        #if canImport(Darwin)
        return nil
        #else
        return Bundle.main.executableURL?.resolvingSymlinksInPath().deletingLastPathComponent()
        #endif
    }

    /// Where a checkout has the helper that was built for this system.
    static var builtHelper: String {
        #if canImport(Darwin)
        return "build/llama/out/universal/\(helperName)"
        #else
        return "build/llama/out/linux-x86_64/\(helperName)"
        #endif
    }

    /// What the environment says for one of the places above: DUCKDB_APP_<name>, when it is
    /// not empty.
    public static func setting(_ name: String, _ environment: [String: String]) -> String? {
        environment["DUCKDB_APP_" + name].flatMap { $0.isEmpty ? nil : $0 }
    }

    public static func helper(bundle: Bundle = .main, environment: [String: String] = ProcessInfo.processInfo.environment) -> URL? {
        var candidates: [URL] = []
        if let path = setting("LLAMA_SERVER", environment) { candidates.append(URL(fileURLWithPath: path)) }
        if let besideProgram { candidates.append(besideProgram.appendingPathComponent(helperName)) }
        if bundle.bundleURL.pathExtension == "app" { candidates.append(bundle.bundleURL.appendingPathComponent("Contents/Helpers/\(helperName)")) }
        else if let checkout { candidates.append(checkout.appendingPathComponent(builtHelper)) }
        return candidates.first { FileManager.default.isExecutableFile(atPath: $0.path) }
    }

    public static func cheatSheet(bundle: Bundle = .main, environment: [String: String] = ProcessInfo.processInfo.environment) -> String? {
        var candidates: [URL] = []
        if let path = setting("ASSISTANT_RESOURCES", environment) { candidates.append(URL(fileURLWithPath: path, isDirectory: true)) }
        if let besideProgram { candidates.append(besideProgram.appendingPathComponent("Assistant", isDirectory: true)) }
        if let resources = bundle.resourceURL { candidates.append(resources.appendingPathComponent("Assistant", isDirectory: true)) }
        if let checkout { candidates.append(checkout.appendingPathComponent("Resources/Assistant", isDirectory: true)) }
        for folder in candidates {
            if let text = try? String(contentsOf: folder.appendingPathComponent(cheatSheetName), encoding: .utf8), !text.isEmpty { return text }
        }
        return nil
    }

    /// The documentation pack (scripts/build-docs-pack.sh): Contents/Resources/Assistant/docs.duckdb
    /// of the app; `DUCKDB_APP_ASSISTANT_RESOURCES`; in a checkout, build/knowledge. `nil`: there is none.
    public static let docsPackName = "docs.duckdb"
    public static func docsPack(bundle: Bundle = .main, environment: [String: String] = ProcessInfo.processInfo.environment) -> URL? {
        var candidates: [URL] = []
        if let path = setting("ASSISTANT_RESOURCES", environment) { candidates.append(URL(fileURLWithPath: path, isDirectory: true)) }
        if let besideProgram { candidates.append(besideProgram.appendingPathComponent("Assistant", isDirectory: true)) }
        if let resources = bundle.resourceURL { candidates.append(resources.appendingPathComponent("Assistant", isDirectory: true)) }
        if let checkout { candidates.append(checkout.appendingPathComponent("build/knowledge", isDirectory: true)) }
        return candidates.map { $0.appendingPathComponent(docsPackName) }.first { FileManager.default.fileExists(atPath: $0.path) }
    }

    /// The app's own folder: the models are in it. Not on a Mac: $XDG_DATA_HOME/duckdb-app.
    public static func supportDirectory(home: String, environment: [String: String] = ProcessInfo.processInfo.environment) -> URL {
        #if canImport(Darwin)
        return URL(fileURLWithPath: home, isDirectory: true).appendingPathComponent("Library/Application Support/DuckDB", isDirectory: true)
        #else
        return xdg("XDG_DATA_HOME", default: ".local/share", home: home, environment: environment)
        #endif
    }

    /// Where the helper's pid file is kept: `DUCKDB_APP_CACHE_DIR` when set; else the app's own
    /// folder (not on a Mac: $XDG_CACHE_HOME/duckdb-app).
    public static func stateDirectory(home: String, environment: [String: String] = ProcessInfo.processInfo.environment) -> URL {
        if let path = setting("CACHE_DIR", environment) { return URL(fileURLWithPath: path, isDirectory: true).appendingPathComponent("Assistant", isDirectory: true) }
        #if canImport(Darwin)
        return supportDirectory(home: home, environment: environment).appendingPathComponent("Assistant", isDirectory: true)
        #else
        return xdg("XDG_CACHE_HOME", default: ".cache", home: home, environment: environment).appendingPathComponent("Assistant", isDirectory: true)
        #endif
    }

    #if !canImport(Darwin)
    /// A folder of the XDG base directories, for this program: $<variable>/duckdb-app, when the
    /// variable is an absolute path (as the specification wants), else <home>/<default>/duckdb-app.
    static func xdg(_ variable: String, default fallback: String, home: String, environment: [String: String]) -> URL {
        let base: URL
        if let path = environment[variable], path.hasPrefix("/") { base = URL(fileURLWithPath: path, isDirectory: true) }
        else { base = URL(fileURLWithPath: home, isDirectory: true).appendingPathComponent(fallback, isDirectory: true) }
        return base.appendingPathComponent("duckdb-app", isDirectory: true)
    }
    #endif

    /// How many of the model's layers go on the GPU: `DUCKDB_APP_GPU_LAYERS`, else all of them.
    public static func gpuLayers(environment: [String: String] = ProcessInfo.processInfo.environment) -> Int {
        setting("GPU_LAYERS", environment).flatMap { Int($0) }.map { max(0, $0) } ?? LlamaHelperConfiguration.allLayers
    }

    public static func library(home: String, bundle: Bundle = .main, environment: [String: String] = ProcessInfo.processInfo.environment) -> LlamaModelLibrary {
        var folders: [URL] = []
        if let path = setting("MODELS_DIR", environment) { folders.append(URL(fileURLWithPath: path, isDirectory: true)) }
        // (Only a preview build reads the key: a release looks in its own folder and nowhere else.)
        if bundle.bundleIdentifier?.hasSuffix(".preview") == true, let path = bundle.object(forInfoDictionaryKey: developmentModelsKey) as? String, !path.isEmpty {
            folders.append(URL(fileURLWithPath: path, isDirectory: true))
        }
        var files: [URL] = []
        if let path = setting("MODEL_PATH", environment) { files.append(URL(fileURLWithPath: path)) }
        return LlamaModelLibrary(directory: supportDirectory(home: home, environment: environment).appendingPathComponent("Models", isDirectory: true), readOnlyDirectories: folders, files: files)
    }

    /// The runtime, when its helper is there; `nil` otherwise (a build without it).
    public static func make(home: String = NSHomeDirectory(), bundle: Bundle = .main, environment: [String: String] = ProcessInfo.processInfo.environment,
                            idleSeconds: Double = 300) -> LlamaRuntime? {
        guard let executable = helper(bundle: bundle, environment: environment) else { return nil }
        let library = library(home: home, bundle: bundle, environment: environment)
        let helper = LlamaHelper(configuration: LlamaHelperConfiguration(executable: executable, idleSeconds: idleSeconds,
                                                                         stateDirectory: stateDirectory(home: home, environment: environment),
                                                                         gpuLayers: gpuLayers(environment: environment)))
        let assistant = LlamaAssistant(helper: helper, models: library, cheatSheet: cheatSheet(bundle: bundle, environment: environment))
        if let path = setting("LLAMA_TRACE", environment) { assistant.traceDirectory = URL(fileURLWithPath: path, isDirectory: true) }
        return LlamaRuntime(assistant: assistant, library: library)
    }
}
