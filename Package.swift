// swift-tools-version:5.9
import PackageDescription
import Foundation

// DuckDB.app: a small AppKit app whose windows are terminals (SwiftTerm) running the DuckDB
// command line client, plus the updater (Sparkle). The client itself is not built here;
// scripts/fetch-duckdb.sh downloads the official binary and scripts/build-app.sh puts it into
// the bundle. The same script fetches the engine the app links for its own (non-terminal)
// windows; ARCHITECTURE.md has the module map.

// With Command Line Tools only (no Xcode), the Swift Testing macro plugin is outside the default
// plugin search path, so the test target has to be pointed at it. This must not happen when
// Xcode is the active toolchain: Xcode finds its own plugin, and the CLT copy may not match
// its compiler.
func commandLineToolsAreActive() -> Bool {
    let clt = "/Library/Developer/CommandLineTools"
    if let dir = ProcessInfo.processInfo.environment["DEVELOPER_DIR"], !dir.isEmpty {
        return dir.hasPrefix(clt)
    }
    if let selected = try? FileManager.default.destinationOfSymbolicLink(atPath: "/var/db/xcode_select_link") {
        return selected.hasPrefix(clt)
    }
    return !FileManager.default.fileExists(atPath: "/Applications/Xcode.app")
}
let cltTestingPlugins = "/Library/Developer/CommandLineTools/usr/lib/swift/host/plugins/testing"
let testSettings: [SwiftSetting] =
    commandLineToolsAreActive() && FileManager.default.fileExists(atPath: cltTestingPlugins)
    ? [.unsafeFlags(["-plugin-path", cltTestingPlugins])] : []

// The engine of the app's own windows: DuckDB's official static libraries and C headers, of the
// same version as the bundled CLI, fetched into build/duckdb/<version>/engine by
// scripts/fetch-duckdb.sh (build/engine points at the version fetched last). CDuckDB is the C
// module over the headers and carries the link flags, so that whatever depends on it links the
// same engine and nothing else has to know where it is. (On the Mac the archives are linked
// once, into a dynamic library: see below.)
let engineDir = Context.packageDirectory + "/build/engine"
// The engine, the extensions the official CLI links as well, and what INSTALL and LOAD need.
// httpfs_extension, ssl and crypto are not DuckDB's download: scripts/build-httpfs.sh builds
// them (httpfs from the sources of DuckDB's own extension, with OpenSSL) into the same directory.
// fts_extension (full-text search) likewise: scripts/build-fts.sh, from DuckDB's duckdb-fts.
let engineLibraries = ["duckdb_static", "core_functions_extension", "autocomplete_extension", "icu_extension",
                       "json_extension", "parquet_extension", "duckdb_loadable_extensions", "duckdb_httplib",
                       "httpfs_extension", "ssl", "crypto", "fts_extension"]
let engineMissing = engineLibraries.filter { !FileManager.default.fileExists(atPath: engineDir + "/lib/lib" + $0 + ".a") }
    + ["duckdb.h", "duckdb_v2.h", "duckdb_static_extension.h"].filter { !FileManager.default.fileExists(atPath: engineDir + "/include/" + $0) }
if !engineMissing.isEmpty {
    // (Shown when SwiftPM evaluates this file, which it does not do on every build. What always
    // shows is where the build stops: "'run-scripts-fetch-duckdb-first.h' file not found", the
    // first include of Sources/CDuckDB/include/shim.h.)
    FileHandle.standardError.write(Data("DuckDB.app: the DuckDB engine is missing (\(engineMissing.joined(separator: ", ")) not in build/engine). Run scripts/fetch-duckdb.sh first.\n".utf8))
}
let engineInclude = ["-I", engineDir + "/include"]
#if os(macOS)
// On the Mac those archives are linked once, into one dynamic library
// (scripts/build-duckdb-dylib.sh, which scripts/fetch-duckdb.sh runs at its end:
// build/engine/lib/libduckdb-app.dylib; it exports the C API only and links the system's
// libcurl, with which httpfs makes its requests), and everything links against that: the
// bundle holds DuckDB once, in Contents/Frameworks, for the app and for its Quick Look
// extension. Its install name is @rpath/libduckdb-app.dylib; what is built here finds it in
// build/engine/lib (the rpath below, which scripts/build-app.sh takes out of what goes into
// the bundle).
if engineMissing.isEmpty, !FileManager.default.fileExists(atPath: engineDir + "/lib/libduckdb-app.dylib") {
    FileHandle.standardError.write(Data("DuckDB.app: build/engine/lib/libduckdb-app.dylib is missing. Run scripts/build-duckdb-dylib.sh first.\n".utf8))
}
let engineLink: [LinkerSetting] = [
    .unsafeFlags(["-L" + engineDir + "/lib", "-Xlinker", "-rpath", "-Xlinker", engineDir + "/lib"]),
    .linkedLibrary("duckdb-app"),
]
#else
// Linux (scripts/build-linux.sh puts the same libraries into build/engine): the archives as one
// group, because the linker there reads each archive once, in the order given; libcurl is the
// system's here too (build/engine/lib/libcurl.so points at it); and GNU's C++ library. The
// linker is the toolchain's lld: gold, which swiftc would take, does not get through DuckDB's
// archive in a quarter of an hour. lld must be told to keep the sections Swift finds at run
// time (`-z nostart-stop-gc`): without it the protocol conformances of our own types are thrown
// away, every `as? SomeProtocol` on them is nil, and URLSession calls no delegate.
let engineLink: [LinkerSetting] = [.unsafeFlags(
    ["-use-ld=lld", "-Xlinker", "-z", "-Xlinker", "nostart-stop-gc", "-L" + engineDir + "/lib", "-Xlinker", "--start-group"] + engineLibraries.map { "-l" + $0 } + ["-Xlinker", "--end-group",
     // (The C++ library by its file's name: on Ubuntu 22.04 the compiler looks in the newest
     // gcc's folder, which has no libstdc++.so unless that gcc's -dev package is installed.)
     "-lcurl", "-l:libstdc++.so.6", "-lm", "-ldl", "-lpthread"])]
#endif
// A Swift target that imports CDuckDB has to find duckdb.h as well, and so has every target
// that depends on one (the compiler looks at the modules behind a module, too).
let engineSwift: [SwiftSetting] = [.unsafeFlags(engineInclude.flatMap { ["-Xcc", $0] })]

// Only Linux uses the fallback (the Mac has CryptoKit).
let sha256Fallback: Target.Dependency = .target(name: "SHA256Fallback", condition: .when(platforms: [.linux]))

// What is the same everywhere: the engine, the contract with the model and its runtime, the
// models of the windows, and the command-line version of asking. Foundation only.
let portableTargets: [Target] = [
    // The C module over DuckDB's headers (duckdb.h, the stable C API; duckdb_v2.h, of which only
    // the tokenizer and the parser are used). Only DuckDBEngine imports it.
    .target(name: "CDuckDB", path: "Sources/CDuckDB",
            cSettings: [.unsafeFlags(engineInclude)],
            linkerSettings: engineLink),
    // The engine behind the app's own windows: the public contract (protocols and value types)
    // and its implementation on DuckDB. Foundation only; see ARCHITECTURE.md.
    .target(name: "DuckDBEngine", dependencies: ["CDuckDB", sha256Fallback], path: "Sources/DuckDBEngine",
            swiftSettings: engineSwift),
    // The same contract with canned data, delays and progress: for building and testing the
    // user interface without a database. Knows nothing of CDuckDB.
    .target(name: "DuckDBEngineMock", dependencies: ["DuckDBEngine"], path: "Sources/DuckDBEngineMock", swiftSettings: engineSwift),
    // Models and controllers of the windows (query tabs, live querying, result paging); no views.
    // Asking in plain language: the contract between the app and a local model (catalogue,
    // session, tools, documentation), and a scripted stand-in for it. Foundation only;
    // knows nothing of DuckDB or of any runtime. See ARCHITECTURE.md, "Asking DuckDB".
    .target(name: "Assistant", path: "Sources/Assistant"),
    // Charts: Vega-Lite's JSON grammar as the description of a chart, checked and compiled to a
    // scene of plain values (groups, rects, lines, symbols, text). The algorithms are ported
    // from Vega, Vega-Lite and d3 (ThirdParty/vega). Foundation only; drawing is ChartViews.
    .target(name: "VegaLite", path: "Sources/VegaLite"),
    .testTarget(name: "VegaLiteTests", dependencies: ["VegaLite"], path: "Tests/VegaLiteTests", exclude: ["Fixtures"], swiftSettings: testSettings),
    .target(name: "Workbench", dependencies: ["DuckDBEngine", "Assistant", "VegaLite", sha256Fallback], path: "Sources/Workbench", swiftSettings: engineSwift),
    // The runtime behind the Assistant contract: a local model run by llama.cpp's server as
    // a bundled helper on 127.0.0.1 (scripts/build-llama.sh). Foundation only.
    .target(name: "AssistantLlama", dependencies: ["Assistant", sha256Fallback], path: "Sources/AssistantLlama"),
    // SHA-256 where there is no CryptoKit (Linux): the three places that hash import it
    // there under CryptoKit's names. Our own few lines, no package; on the Mac it is only
    // built for its test, which holds it against CryptoKit.
    .target(name: "SHA256Fallback", path: "Sources/SHA256Fallback"),
    // `--ask`: a conversation without a window, printed (and written as JSON for the
    // evaluation). One implementation for the app's `DuckDB --ask` and for `duckdb-ask`.
    .target(name: "AskCommandLine", dependencies: ["DuckDBEngine", "Assistant", "Workbench", "AssistantLlama"], path: "Sources/AskCommandLine",
            swiftSettings: engineSwift),
    // The command-line version of the Ask agent: the portable targets only (no AppKit), so
    // that it builds on Linux too (scripts/build-linux.sh; docs/DEVELOPING.md, "duckdb-ask on Linux").
    .executableTarget(name: "duckdb-ask", dependencies: ["AskCommandLine"], path: "Sources/DuckDBAsk", swiftSettings: engineSwift),
    .testTarget(name: "AssistantTests", dependencies: ["Assistant"], path: "Tests/AssistantTests", swiftSettings: testSettings),
    .testTarget(name: "SHA256FallbackTests", dependencies: ["SHA256Fallback"], path: "Tests/SHA256FallbackTests", swiftSettings: testSettings),
    // The runtime against a stand-in for the helper (Fixtures/fake-llama-server.py), and, when
    // DUCKDB_APP_MODEL_PATH names a model file, against the real helper, a model and DuckDB.
    .testTarget(name: "AssistantLlamaTests", dependencies: ["AssistantLlama", "Assistant", "Workbench", "DuckDBEngine", sha256Fallback], path: "Tests/AssistantLlamaTests",
                exclude: ["Fixtures"], swiftSettings: testSettings + engineSwift),
    .testTarget(name: "DuckDBEngineTests", dependencies: ["DuckDBEngine", "DuckDBEngineMock"], path: "Tests/DuckDBEngineTests",
                swiftSettings: testSettings + engineSwift),
    // Workbench without a screen: the editor's logic and live querying (Editor*, LiveQuery*),
    // and the window's models.
    .testTarget(name: "WorkbenchTests", dependencies: ["Workbench", "DuckDBEngine", "DuckDBEngineMock", "Assistant"], path: "Tests/WorkbenchTests",
                swiftSettings: testSettings + engineSwift),
]

// The Mac app, and what only it needs. On Linux none of it is in the package (and nothing is
// fetched for it): there the package is `duckdb-ask` and the tests of the portable targets.
#if os(macOS)
let appDependencies: [Package.Dependency] = [
    // Two dependencies, both pinned exactly; bump deliberately.
    // The updater.
    .package(url: "https://github.com/sparkle-project/Sparkle", exact: "2.10.1"),
    // The terminal emulation of the app's windows (MIT). 1.11.2 is the newest release that
    // builds with the Command Line Tools alone: from 1.12.0 on the package has a Metal
    // shader among its resources, and compiling that needs `metal`, which only Xcode has
    // (the app does not use the Metal renderer). See docs/DEVELOPING.md, "SwiftTerm".
    .package(url: "https://github.com/migueldeicaza/SwiftTerm", exact: "1.11.2"),
]
let appTargets: [Target] = [
    // Views of the app that are checked without the app (the executable cannot be imported by
    // tests): AppKit and Core Animation only. Today the line that says the app is working.
    .target(name: "AppViews", path: "Sources/AppViews"),
    .testTarget(name: "AppViewsTests", dependencies: ["AppViews"], path: "Tests/AppViewsTests", swiftSettings: testSettings),
    // Charts on screen: draws a compiled scene (VegaLite) with Core Graphics, as a view with
    // hover and a description for VoiceOver, and as PNG and PDF. AppKit; no web view.
    .target(name: "ChartViews", dependencies: ["VegaLite"], path: "Sources/ChartViews"),
    .testTarget(name: "ChartViewsTests", dependencies: ["ChartViews", "VegaLite"], path: "Tests/ChartViewsTests", swiftSettings: testSettings),
    // A spec to a picture from the command line: for working on the renderer and for the
    // pictures in build/chart-shots. Not in the app's bundle (scripts/build-app.sh copies the
    // products it names, and this is none of them).
    .executableTarget(name: "chart-tool", dependencies: ["VegaLite", "ChartViews"], path: "Sources/ChartTool"),
    // The chart renderer held against the real Vega-Lite and Vega, which this target (and only
    // this one) runs in the system's JavaScriptCore; the bundles are fetched into build/vega-ref
    // by scripts/fetch-vega-reference.sh and are in no product. Skipped when they are not there.
    .testTarget(name: "VegaLiteReferenceTests", dependencies: ["VegaLite"], path: "Tests/VegaLiteReferenceTests", exclude: ["Corpus"], swiftSettings: testSettings),
    // What can be tested without a screen: where the app is, the move to Applications, the
    // shell PATH, a program on a pseudo-terminal and its environment. Foundation only.
    .target(name: "LauncherCore", dependencies: ["CPty"], path: "Sources/LauncherCore"),
    // Starting a program on a pseudo-terminal: the steps between fork and exec, in C.
    .target(name: "CPty", path: "Sources/CPty"),
    .executableTarget(
        name: "DuckDB",
        dependencies: ["AppViews", "ChartViews", "VegaLite", .product(name: "Sparkle", package: "Sparkle"), .product(name: "SwiftTerm", package: "SwiftTerm"), "LauncherCore",
                       "DuckDBEngine", "Workbench", "Assistant", "AssistantLlama", "AskCommandLine",
                       // The canned engine behind `DuckDB --mock-engine` and `DuckDB --editor-demo`, for developing the interface.
                       "DuckDBEngineMock"],
        path: "Sources/DuckDB",
        swiftSettings: engineSwift,
        linkerSettings: [.unsafeFlags([
            // Only what is reachable stays in the binary.
            "-Xlinker", "-dead_strip",
            // The app bundle: Contents/MacOS/DuckDB -> Contents/Frameworks (Sparkle.framework, DuckDB's library)
            "-Xlinker", "-rpath", "-Xlinker", "@executable_path/../Frameworks",
        ])]),
    // Quick Look: what the Finder shows for a Parquet file and for a SQL file when Space is
    // pressed. The files are somebody else's, so each preview has a small reader of its own
    // that opens DuckDB locked down. PreviewSupport and SQLPreview are the only targets besides
    // DuckDBEngine that import CDuckDB:
    //   PreviewSupport   which built-in extensions the extension's process registers, a
    //                    connection for fixed statements with bound values, the time limit
    //   ParquetPreview   the first rows of one Parquet file, by three fixed statements
    //   SQLPreview       a SQL file formatted and coloured as the editor does it (Workbench's
    //                    formatter and colouring over a syntax object of its own); the file's
    //                    text is tokenized and parsed, never run
    //   DatabasePreview  what is in a DuckDB or SQLite database file and the first rows of a
    //                    table: a DuckDB file by the app's DuckDB, read-only and locked down;
    //                    a SQLite file by the system's SQLite (libsqlite3, part of macOS, no
    //                    package), read-only, immutable and defensive
    //   CPreviewSQLite   the one call of SQLite's that Swift cannot make (it is variadic)
    //   QuickLookViews   the table and the text view (AppKit)
    //   QuickLookPreview the extension's executable: scripts/build-app.sh makes
    //                    Contents/PlugIns/QuickLook.appex around it. An app extension has no
    //                    main(): its entry point is Foundation's NSExtensionMain, and it may
    //                    only use API that is safe in one.
    //   quicklook-check  the same reading as a program, for the build's checks and for pictures
    .target(name: "PreviewSupport", dependencies: ["CDuckDB"], path: "Sources/PreviewSupport", swiftSettings: engineSwift),
    .target(name: "ParquetPreview", dependencies: ["PreviewSupport"], path: "Sources/ParquetPreview", swiftSettings: engineSwift),
    .target(name: "SQLPreview", dependencies: ["CDuckDB", "PreviewSupport", "DuckDBEngine", "Workbench"], path: "Sources/SQLPreview", swiftSettings: engineSwift),
    .target(name: "CPreviewSQLite", path: "Sources/CPreviewSQLite", linkerSettings: [.linkedLibrary("sqlite3")]),
    .target(name: "DatabasePreview", dependencies: ["PreviewSupport", "CPreviewSQLite"], path: "Sources/DatabasePreview", swiftSettings: engineSwift),
    .target(name: "QuickLookViews", dependencies: ["ParquetPreview", "SQLPreview", "DatabasePreview", "PreviewSupport", "Workbench", "LauncherCore"], path: "Sources/QuickLookViews",
            swiftSettings: engineSwift),
    .executableTarget(
        name: "QuickLookPreview",
        dependencies: ["QuickLookViews", "ParquetPreview", "SQLPreview", "DatabasePreview", "PreviewSupport"],
        path: "Sources/QuickLookPreview",
        swiftSettings: engineSwift + [.unsafeFlags(["-application-extension", "-parse-as-library"])],
        linkerSettings: [.unsafeFlags([
            "-Xlinker", "-e", "-Xlinker", "_NSExtensionMain",
            "-Xlinker", "-application_extension",
            "-Xlinker", "-dead_strip",
            // Contents/PlugIns/QuickLook.appex/Contents/MacOS/QuickLook -> Contents/Frameworks (DuckDB's library)
            "-Xlinker", "-rpath", "-Xlinker", "@executable_path/../../../../Frameworks",
        ])]),
    .executableTarget(name: "quicklook-check", dependencies: ["ParquetPreview", "SQLPreview", "DatabasePreview", "CPreviewSQLite", "PreviewSupport", "QuickLookViews"], path: "Sources/QuickLookCheck",
                      swiftSettings: engineSwift),
    .testTarget(name: "QuickLookTests", dependencies: ["ParquetPreview", "SQLPreview", "DatabasePreview", "CPreviewSQLite", "PreviewSupport", "QuickLookViews", "DuckDBEngine", "Workbench", "LauncherCore"],
                path: "Tests/QuickLookTests", exclude: ["Fixtures"], swiftSettings: testSettings + engineSwift),
    // The app itself, imported by its tests: the built-in help held against the real menus,
    // settings and constants (Tests/AppTests/HelpTests.swift).
    .testTarget(name: "AppTests", dependencies: ["DuckDB", "Workbench", "LauncherCore", "AssistantLlama", "Assistant", "DuckDBEngine"], path: "Tests/AppTests",
                swiftSettings: testSettings + engineSwift),
    // SwiftTerm is here for its terminal emulation without a view (what the window answers
    // to what a program prints: Tests/LauncherCoreTests/TerminalEmulationTests.swift).
    .testTarget(name: "LauncherCoreTests", dependencies: ["LauncherCore", .product(name: "SwiftTerm", package: "SwiftTerm")],
                path: "Tests/LauncherCoreTests", swiftSettings: testSettings),
]
#else
let appDependencies: [Package.Dependency] = []
let appTargets: [Target] = []
#endif

let package = Package(
    name: "DuckDB",
    // macOS 13: the lowest this toolchain (Command Line Tools, Swift 6.4) links for both arm64 and
    // x86_64; below it the x86_64 Swift back-deployment library is missing. The CLI needs 11.0, Sparkle
    // 10.13). scripts/build-app.sh checks that the bundle does not promise less than its parts.
    platforms: [.macOS(.v13)],
    dependencies: appDependencies,
    targets: appTargets + portableTargets
)
