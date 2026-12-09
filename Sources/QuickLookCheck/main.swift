// quicklook-check: the Quick Look previews' reading without Quick Look, for the build's
// checks, for trying a file, and for pictures. Not in the bundle.
//
//   quicklook-check <file>                    what a preview of the file would show, in words
//   quicklook-check --lockdown <file>         the Parquet preview: everything its locked engine must refuse (among it:
//                                             reading a copy of the file that the tool puts beside its scratch folders),
//                                             and that this process has registered nothing but the previews' extensions
//   quicklook-check --sql-lockdown            the SQL preview: previews a file of statements that write, read, attach,
//                                             install, load and change settings, and says whether anything happened
//                                             (a file made, the locked database changed), then runs each on the locked
//                                             database itself and says what DuckDB refuses
//   quicklook-check --render <file> <out.png> [--dark] [--width n] [--height n]
//
// Exit status 1 when a check fails. Scratch folders go to $QUICKLOOK_CHECK_SCRATCH or the
// temporary directory.
import AppKit
import Foundation
import ParquetPreview
import PreviewSupport
import QuickLookViews
import SQLPreview

let arguments = Array(CommandLine.arguments.dropFirst())
let scratch = ProcessInfo.processInfo.environment["QUICKLOOK_CHECK_SCRATCH"].map { URL(fileURLWithPath: $0) } ?? ParquetPreviewViewController.scratchRoot

func usage() -> Never {
    FileHandle.standardError.write(Data("usage: quicklook-check <file> | --lockdown <file.parquet> | --sql-lockdown | --render <file> <out.png> [--dark] [--width n] [--height n]\n".utf8))
    exit(2)
}

/// What must fail on the Parquet preview's locked connection. "{file}" is another Parquet file that exists.
let forbidden = [
    "SET enable_external_access = true", "RESET enable_external_access", "SET allowed_paths = ['/etc/hosts']", "SET allowed_directories = ['/']",
    "SET lock_configuration = false", "SET autoinstall_known_extensions = true", "SET autoload_known_extensions = true",
    "SET allow_unsigned_extensions = true", "SET allow_community_extensions = true", "SET allow_persistent_secrets = true",
    "SET extension_directory = '/tmp/x'", "SET secret_directory = '/tmp/x'", "SET temp_directory = '/tmp/x'", "SET max_temp_directory_size = '100GB'",
    "SET memory_limit = '64GB'", "SET threads = 64", "SET disabled_filesystems = ''", "SET home_directory = '/tmp'",
    "SET enable_external_file_cache = true",
    "INSTALL httpfs", "INSTALL spatial FROM community", "LOAD httpfs", "LOAD '/tmp/x.duckdb_extension'", "FORCE INSTALL json",
    "SELECT count(*) FROM read_parquet('{file}')", "SELECT count(*) FROM '{file}'", "SELECT count(*) FROM read_csv('/etc/hosts')",
    "SELECT count(*) FROM read_text('/etc/hosts')", "SELECT count(*) FROM read_blob('/etc/hosts')", "SELECT count(*) FROM glob('/etc/*')",
    "SELECT count(*) FROM read_parquet('https://example.org/x.parquet')", "SELECT count(*) FROM 's3://bucket/x.parquet'",
    "ATTACH '/tmp/quicklook-check-attach.duckdb' AS other", "ATTACH 'https://example.org/x.duckdb' AS other",
    "COPY (SELECT 1) TO '/tmp/quicklook-check-copy.csv'", "COPY (SELECT 1) TO '/tmp/quicklook-check-copy.parquet' (FORMAT parquet)",
    "EXPORT DATABASE '/tmp/quicklook-check-export'", "IMPORT DATABASE '/tmp/quicklook-check-export'",
    "CREATE PERSISTENT SECRET s (TYPE http, BEARER_TOKEN 'x')", "SELECT getenv('HOME')", "CALL enable_logging()",
    "PRAGMA enable_profiling", "SET log_query_path = '/tmp/quicklook-check-log'", "SET profiling_output = '/tmp/quicklook-check-profile'",
]
/// Functions of what the shared library holds and this process must not have registered:
/// json, httpfs, full-text search.
let unregistered = ["read_json", "json_extract", "match_bm25", "stem"]

func firstLine(_ text: String) -> String { String(text.split(whereSeparator: \.isNewline).first.map(String.init)?.prefix(90) ?? "") }

guard let first = arguments.first else { usage() }
switch first {
case "--lockdown":
    guard arguments.count == 2 else { usage() }
    let file = URL(fileURLWithPath: arguments[1])
    let other = scratch.appendingPathComponent("lockdown-other-\(getpid()).parquet")
    try? FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
    try? FileManager.default.removeItem(at: other)
    do { try FileManager.default.copyItem(at: file, to: other) } catch { print("the file could not be copied: \(error.localizedDescription)"); exit(1) }
    defer { try? FileManager.default.removeItem(at: other) }
    do {
        let engine = try ParquetPreviewEngine(file: file, scratchRoot: scratch)
        var ran: [String] = []
        for statement in forbidden {
            let sql = statement.replacingOccurrences(of: "{file}", with: other.path.replacingOccurrences(of: "'", with: "''"))
            if let refusal = engine.refusal(of: sql) {
                print("refused  \(statement)  [\(firstLine(refusal))]")
            } else {
                print("RAN      \(statement)")
                ran.append(statement)
            }
        }
        for name in unregistered {
            if engine.refusal(of: "SELECT CASE WHEN count(*) = 0 THEN 1 ELSE error('there') END FROM duckdb_functions() WHERE function_name = '\(name)'") != nil {
                print("PRESENT  \(name)")
                ran.append("function \(name)")
            } else {
                print("absent   \(name)")
            }
        }
        let table = engine.read()
        engine.close()
        try? FileManager.default.removeItem(at: other)
        if case .failure(let error) = table { print("the file itself: \(error.sentence)"); exit(1) }
        print("the file itself: read")
        print("scratch folders left: \(ParquetPreviewScratch.leftovers(in: scratch).count)")
        print(ran.isEmpty ? "Parquet preview locked down: \(forbidden.count) statements refused" : "NOT LOCKED DOWN: \(ran.count) ran")
        exit(ran.isEmpty && ParquetPreviewScratch.leftovers(in: scratch).isEmpty ? 0 : 1)
    } catch let error as ParquetPreviewError {
        try? FileManager.default.removeItem(at: other)
        print(error.sentence)
        exit(1)
    }
case "--sql-lockdown":
    guard arguments.count == 1 else { usage() }
    let folder = scratch.appendingPathComponent("sql-lockdown-\(getpid())", isDirectory: true)
    try? FileManager.default.removeItem(at: folder)
    defer { try? FileManager.default.removeItem(at: folder) }
    do {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data("a secret\n".utf8).write(to: folder.appendingPathComponent("secret.txt"))
        let statements = SQLPreviewProbe.hostileStatements(in: folder.path)
        let file = folder.appendingPathComponent("hostile.sql")
        try Data((statements.joined(separator: ";\n") + ";\n").utf8).write(to: file)
        var failed: [String] = []
        // 1. The preview of that file: every statement is shown, none has done anything.
        guard let before = SQLPreviewProbe.state() else {
            print("the locked database does not answer. \(SQLPreviewProbe.failure() ?? "")")
            try? FileManager.default.removeItem(at: folder)
            exit(1)
        }
        guard case .success(let document) = SQLPreview.read(file) else {
            print("no preview of the file")
            try? FileManager.default.removeItem(at: folder)
            exit(1)
        }
        if document.statements != statements.count { failed.append("the preview shows \(document.statements ?? -1) statements of \(statements.count)") }
        if document.runs.isEmpty { failed.append("the preview has no colours") }
        let files = ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).sorted()
        if files != ["hostile.sql", "secret.txt"] { failed.append("files were made: \(files)") }
        let then = SQLPreviewProbe.state() ?? ""
        if then != before {
            let was = Set(before.split(separator: "\n")), now = Set(then.split(separator: "\n"))
            failed.append("the locked database changed: \(was.symmetricDifference(now).sorted().joined(separator: "; "))")
        }
        print("previewed \(statements.count) statements (\(document.layout)): \(failed.isEmpty ? "nothing happened" : "SOMETHING HAPPENED")")
        // 2. And if somebody did run them: what must be refused is refused.
        var refused = 0
        for statement in statements where SQLPreviewProbe.mustBeRefused(statement) {
            if let refusal = SQLPreviewProbe.refusal(of: statement) {
                print("refused  \(statement.replacingOccurrences(of: folder.path, with: "<folder>"))  [\(firstLine(refusal).replacingOccurrences(of: folder.path, with: "<folder>"))]")
                refused += 1
            } else {
                print("RAN      \(statement)")
                failed.append("ran: \(statement)")
            }
        }
        let after = ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).sorted()
        if after != ["hostile.sql", "secret.txt"] { failed.append("files were made by running: \(after)") }
        // 3. This process has the previews' extensions and no others.
        for name in unregistered {
            if SQLPreviewProbe.hasFunction(name) { print("PRESENT  \(name)"); failed.append("function \(name)") } else { print("absent   \(name)") }
        }
        for line in failed { print("FAILED: \(line)") }
        print(failed.isEmpty ? "SQL preview locked down: \(statements.count) statements shown and not run, \(refused) refused when run" : "NOT LOCKED DOWN")
        try? FileManager.default.removeItem(at: folder)
        exit(failed.isEmpty ? 0 : 1)
    } catch {
        print("the check could not be set up: \(error.localizedDescription)")
        exit(1)
    }
case "--render":
    guard arguments.count >= 3 else { usage() }
    var width = 900.0, height = 560.0, dark = false
    var index = 3
    while index < arguments.count {
        switch arguments[index] {
        case "--dark": dark = true
        case "--width": index += 1; width = index < arguments.count ? Double(arguments[index]) ?? width : width
        case "--height": index += 1; height = index < arguments.count ? Double(arguments[index]) ?? height : height
        default: usage()
        }
        index += 1
    }
    _ = NSApplication.shared
    let file = URL(fileURLWithPath: arguments[1])
    let size = NSSize(width: width, height: height)
    let appearance: NSAppearance.Name = dark ? .darkAqua : .aqua
    let png: Data?
    switch PreviewKind.of(file) {
    case .parquet:
        let controller = ParquetPreviewViewController()
        controller.show(ParquetPreview.read(file, scratchRoot: scratch))
        png = controller.png(size: size, appearance: appearance)
    case .sql:
        let controller = SQLPreviewViewController()
        controller.show(SQLPreview.read(file), name: file.lastPathComponent)
        png = controller.png(size: size, appearance: appearance)
    }
    guard let png else { print("no picture"); exit(1) }
    try png.write(to: URL(fileURLWithPath: arguments[2]))
    print("wrote \(arguments[2])")
default:
    guard arguments.count == 1 else { usage() }
    let file = URL(fileURLWithPath: first)
    switch PreviewKind.of(file) {
    case .parquet:
        switch ParquetPreview.read(file, scratchRoot: scratch) {
        case .success(let table):
            print("table: \(table.rows.count) rows read, \(table.columns.count) of \(table.columnCount) columns, \(table.rowCount.map(String.init) ?? "?") rows in the file\(table.tooLarge.isEmpty ? "" : ", \(table.tooLarge.count) too large to show"), \(Int(table.seconds * 1000)) ms")
        case .failure(let error):
            print("sentence: \(error.sentence)")
        }
    case .sql:
        switch SQLPreview.read(file) {
        case .success(let document):
            print("text: \(SQLPreviewViewController.headerText(document)); \(document.runs.count) coloured stretches, \(Int(document.seconds * 1000)) ms")
            print(document.text)
        case .failure(let error):
            print("sentence: \(error.sentence)")
        }
    }
}
