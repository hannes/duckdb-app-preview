// What an error carries for the one who has to repair the statement: DuckDB's error type, the
// message, the candidates DuckDB offers, the place, the line with a caret as the command line
// client prints it, and which of the usual causes it is.
import Foundation
import Testing
@testable import DuckDBEngine
import DuckDBEngineMock

@Suite struct WhatAnErrorSays {
    private func prepared(_ scratch: Scratch) async throws -> (Instance, Session) {
        let instance = try await scratch.open()
        let session = try instance.newSession()
        #expect(await session.run("CREATE TABLE sales(amount_usd INTEGER, day DATE, customer VARCHAR)", onProgress: nil).error == nil)
        return (instance, session)
    }

    /// The error of a statement, by each way a statement gets to DuckDB: they must agree.
    private func error(_ session: Session, _ sql: String, sourceLocation: SourceLocation = #_sourceLocation) async throws -> SQLError {
        let run = try #require(await session.run(sql, onProgress: nil).error, "\(sql) ran", sourceLocation: sourceLocation)
        let readOnly = try #require(await session.runReadOnly(sql).error, "\(sql) ran read-only", sourceLocation: sourceLocation)
        #expect(run == readOnly, "\(sql): \(run.modelFeedback) / \(readOnly.modelFeedback)", sourceLocation: sourceLocation)
        return run
    }

    @Test func aNameThatDoesNotResolveComesWithCandidatesAndItsLine() async throws {
        let scratch = try Scratch()
        let (instance, session) = try await prepared(scratch)

        let column = try await error(session, "SELECT amount FROM sales")
        #expect(column.type == "Binder" && column.kind == .binding && column.subtype == "COLUMN_NOT_FOUND" && column.cause == .other)
        #expect(column.name == "amount" && column.candidates == ["amount_usd", "customer", "day"])
        #expect(column.message == "Referenced column \"amount\" not found in FROM clause!\nCandidate bindings: \"amount_usd\", \"customer\", \"day\"")
        #expect(substring("SELECT amount FROM sales", column.range) == "amount")
        // As the command line client prints it.
        #expect(column.modelFeedback == """
            Binder Error: Referenced column "amount" not found in FROM clause!
            Candidate bindings: "amount_usd", "customer", "day"

            LINE 1: SELECT amount FROM sales
                           ^^^^^^
            """)
        // A check (which binds without running) says the same.
        guard case .invalid(let checked) = await session.check("SELECT amount FROM sales", policy: .standard) else { Issue.record("the check passed"); return }
        #expect(checked == column)
        guard case .failed(let previewed) = await session.preview("SELECT amount FROM sales", policy: .patient) else { Issue.record("the preview ran"); return }
        #expect(previewed.modelFeedback == column.modelFeedback && previewed.candidates == column.candidates)

        let table = try await error(session, "SELECT * FROM sale")
        #expect(table.type == "Catalog" && table.kind == .catalog && table.subtype == "MISSING_ENTRY" && table.name == "sale" && table.candidates == ["sales"])
        #expect(table.modelFeedback == "Catalog Error: Table with name sale does not exist!\nDid you mean \"sales\"?\n\nLINE 1: SELECT * FROM sale\n                      ^^^^")

        let function = try await error(session, "SELECT strlenx(customer) FROM sales")
        #expect(function.type == "Catalog" && function.name == "strlenx" && function.candidates == ["strlen"])

        let alias = try await error(session, "SELECT s.amount_usd FROM sales")
        #expect(alias.type == "Binder" && alias.candidates == ["sales"])

        // The ways a function can be called, one to a candidate.
        let types = try await error(session, "SELECT amount_usd + customer FROM sales")
        #expect(types.type == "Binder" && types.candidates.count > 5 && types.candidates.contains { $0.contains("INTEGER") && $0.contains("->") })
        #expect(types.candidates.allSatisfy { !$0.hasPrefix("\t") && !$0.contains("\n") })

        // Nothing to suggest: no candidates, and still the line.
        let group = try await error(session, "SELECT customer, sum(amount_usd) FROM sales")
        #expect(group.type == "Binder" && group.candidates.isEmpty && group.modelFeedback.contains("\n\nLINE 1: SELECT customer, sum(amount_usd) FROM sales\n               ^^^^^^^^"))
        await instance.close()
    }

    @Test func theLineIsTheOneOfTheCallersText() async throws {
        let scratch = try Scratch()
        let (instance, session) = try await prepared(scratch)
        // The third line of the statement, behind a comment of two lines.
        let sql = "-- revenue\n-- per customer\nSELECT customer, sum(amount_usd)\nFROM sales\nWHERE dayy > DATE '2020-01-01'"
        let wrong = try await error(session, sql)
        #expect(substring(sql, wrong.range) == "dayy" && wrong.candidates == ["day"])
        #expect(wrong.modelFeedback == """
            Binder Error: Referenced column "dayy" not found in FROM clause!
            Candidate bindings: "day"

            LINE 5: WHERE dayy > DATE '2020-01-01'
                          ^^^^
            """)
        // Characters before the place that take more than one byte, or two UTF-16 units.
        let wide = try await error(session, "SELECT 'grüße 🦆', amount FROM sales")
        let before = "LINE 1: SELECT 'grüße 🦆', "
        #expect(wide.modelFeedback.hasSuffix(before + "amount FROM sales\n" + String(repeating: " ", count: before.count) + "^^^^^^"), "\(wide.modelFeedback)")
        // A long line is cut around the place.
        let long = "SELECT " + (1...60).map { "amount_usd AS c\($0)" }.joined(separator: ", ") + ", nope FROM sales"
        let cut = try await error(session, long)
        let lines = cut.modelFeedback.components(separatedBy: "\n")
        let line = try #require(lines.first { $0.hasPrefix("LINE 1: ...") }), caret = try #require(lines.last)
        #expect(line.count < 200 && line.hasSuffix(", nope FROM sales"))
        let at = try #require(line.range(of: "nope"))
        #expect(caret == String(repeating: " ", count: line.distance(from: line.startIndex, to: at.lowerBound)) + "^^^^")

        // The parser's errors, with and without a database.
        let syntax = try await error(session, "SELECT customer FORM sales")
        #expect(syntax.type == "Parser" && syntax.kind == .syntax && syntax.modelFeedback.hasPrefix("Parser Error: syntax error at or near \"sales\"\n\nLINE 1: SELECT customer FORM sales\n"))
        #expect(syntax.modelFeedback.hasSuffix("\n                             ^^^^^"))
        let alone = try #require(scratch.engine.syntax.syntaxError(in: "SELECT 1;\nSELECT customer FORM sales"))
        #expect(alone.modelFeedback.hasSuffix("\n\nLINE 2: SELECT customer FORM sales\n                             ^^^^^"))

        // While running: DuckDB's type, and the place of the value.
        let conversion = try await error(session, "SELECT 'x'::INTEGER")
        #expect(conversion.type == "Conversion" && conversion.kind == .execution && conversion.cause == .other)
        // (DuckDB points at the cast, behind the value.)
        #expect(conversion.modelFeedback == "Conversion Error: Could not convert string 'x' to INT32\n\nLINE 1: SELECT 'x'::INTEGER\n" + String(repeating: " ", count: 18) + "^^^^^^^^^", "\(conversion.modelFeedback)")
        // An error without a place is its type and message.
        let plain = SQLError(kind: .other, type: "", message: "The database connection is closed.")
        #expect(plain.modelFeedback == "The database connection is closed." && plain.lineContext == nil)
        #expect(SQLError(kind: .io, type: "IO", message: "m").withLineContext(in: "SELECT 1").modelFeedback == "IO Error: m")
        await instance.close()
    }

    @Test func filesThatAreNotThereAndFilesThatMayNotBeRead() async throws {
        let scratch = try Scratch()
        let (instance, session) = try await prepared(scratch)
        let directory = scratch.file("files")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let gone = directory.appendingPathComponent("gone.csv").path

        // One file that is not there.
        for sql in ["SELECT * FROM '\(gone)'", "SELECT * FROM read_csv('\(gone)')", "SELECT * FROM read_json('\(gone)')"] {
            let missing = try await error(session, sql)
            #expect(missing.type == "IO" && missing.kind == .io && missing.cause == .fileNotFound(gone), "\(sql): \(missing.cause) \(missing)")
        }
        // A file of a format that is opened by name.
        let parquet = try await error(session, "SELECT * FROM read_parquet('\(directory.path)/gone.parquet')")
        #expect(parquet.cause == .fileNotFound("\(directory.path)/gone.parquet"), "\(parquet.cause) \(parquet)")
        // A pattern that matches nothing.
        for pattern in ["\(directory.path)/*.csv", "\(directory.path)/**/*.parquet", "\(directory.path)/part-[0-9].csv", "\(directory.path)/x?.csv"] {
            let none = try await error(session, "SELECT * FROM read_csv('\(pattern)')")
            #expect(none.cause == .noFilesMatch(pattern), "\(pattern): \(none.cause) \(none)")
            #expect(none.modelFeedback.hasPrefix("IO Error: No files found that match the pattern \"\(pattern)\"\n\nLINE 1: "))
        }
        // A database that is not there.
        let database = try #require(await session.run("ATTACH '\(directory.path)/gone.duckdb' AS gone (READ_ONLY)", onProgress: nil).error)
        // (DuckDB names a database by its resolved path: /private/var/... for /var/...)
        guard case .fileNotFound(let named) = database.cause else { Issue.record("\(database.cause) \(database)"); return }
        #expect(named.hasSuffix("/files/gone.duckdb"))

        // A file that may not be read.
        let locked = directory.appendingPathComponent("locked.csv").path
        FileManager.default.createFile(atPath: locked, contents: Data("a\n1\n".utf8), attributes: [.posixPermissions: 0o000])
        for sql in ["SELECT * FROM '\(locked)'", "SELECT * FROM read_csv('\(locked)')", "SELECT content FROM read_text('\(locked)')"] {
            let denied = try await error(session, sql)
            #expect(denied.type == "IO" && denied.cause == .permissionDenied(locked), "\(sql): \(denied.cause) \(denied)")
        }
        // The engine's own look at files says it the same way.
        func cause(_ body: () async throws -> Void) async -> SQLError.Cause? {
            do { try await body(); return nil } catch let EngineError.sql(error) { return error.cause } catch { return nil }
        }
        #expect(await cause { _ = try await instance.peek(gone) } == .fileNotFound(gone))
        #expect(await cause { _ = try await instance.peek(locked) } == .permissionDenied(locked))
        #expect(await cause { _ = try await instance.listDirectory(directory.path + "/sub") } == .fileNotFound(directory.path + "/sub"))

        // Everything else about files is "other": a file that is there and is not what it is read as.
        try "not parquet".write(toFile: directory.path + "/x.parquet", atomically: true, encoding: .utf8)
        let invalid = try await error(session, "SELECT * FROM read_parquet('\(directory.path)/x.parquet')")
        #expect(invalid.cause == .other && !invalid.type.isEmpty)
        await instance.close()
    }

    @Test func anExtensionThatIsMissingIsNamed() async throws {
        let scratch = try Scratch()
        let (instance, session) = try await prepared(scratch)
        // Automatic installs are off in tests: nothing is downloaded.
        let missing = try await error(session, "SELECT st_point(1, 2)")
        #expect(missing.kind == .missingExtension && missing.missingExtension == "spatial" && missing.cause == .missingExtension("spatial"))
        #expect(missing.modelFeedback.hasPrefix("\(missing.type) Error: "))
        guard case .invalid(let checked) = await session.check("SELECT st_point(1, 2)", policy: .standard) else { Issue.record("the check passed"); return }
        #expect(checked.cause == .missingExtension("spatial"))
        await instance.close()
    }

    @Test func theMockSaysErrorsTheSameWay() async throws {
        let engine = MockEngine()
        let instance = try await engine.open(.memory, options: InstanceOptions())
        let session = try instance.newSession()
        let wrong = try #require(await session.run("SELECT *\nFROM nope", onProgress: nil).error)
        #expect(wrong.type == "Catalog" && wrong.name == "nope" && wrong.candidates == ["notes"] && wrong.cause == .other)
        #expect(wrong.modelFeedback == "Catalog Error: Table with name nope does not exist!\nDid you mean \"notes\"?\n\nLINE 2: FROM nope\n             ^^^^")
        let missing = try #require(await session.run("SELECT spatial_fn(1)", onProgress: nil).error)
        #expect(missing.cause == .missingExtension("spatial"))
        let file = try #require(await session.run("SELECT * FROM 'missing_file.csv'", onProgress: nil).error)
        #expect(file.type == "IO" && file.cause == .fileNotFound("missing_file.csv"))
        let denied = try #require(await session.run("SELECT * FROM 'locked_file.csv'", onProgress: nil).error)
        #expect(denied.cause == .permissionDenied("locked_file.csv"))
    }
}
