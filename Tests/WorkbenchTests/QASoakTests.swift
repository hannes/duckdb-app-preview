// QA: what stays behind after many previews and runs: file descriptors, threads, memory, and
// the tables and bytes of the result store. The long versions run with QA_SOAK=1 (minutes);
// the short ones always.
#if canImport(Darwin)
import Darwin
#endif
import Foundation
import Testing
import DuckDBEngine
@testable import Workbench

struct QAHeld: CustomStringConvertible {
    var descriptors = 0, threads = 0, footprintMB = 0.0
    static func now() -> QAHeld {
        var out = QAHeld()
        out.descriptors = (try? FileManager.default.contentsOfDirectory(atPath: "/dev/fd").count) ?? -1
        #if canImport(Darwin)
        var list: thread_act_array_t?
        var count: mach_msg_type_number_t = 0
        if task_threads(mach_task_self_, &list, &count) == KERN_SUCCESS, let list {
            out.threads = Int(count)
            vm_deallocate(mach_task_self_, vm_address_t(UInt(bitPattern: list)), vm_size_t(Int(count) * MemoryLayout<thread_act_t>.stride))
        }
        var info = task_vm_info_data_t()
        var size = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let result = withUnsafeMutablePointer(to: &info) { $0.withMemoryRebound(to: integer_t.self, capacity: Int(size)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &size) } }
        if result == KERN_SUCCESS { out.footprintMB = Double(info.phys_footprint) / 1_048_576 }
        #else
        // Linux: the threads are the entries of /proc/self/task, the memory is what is resident.
        out.threads = (try? FileManager.default.contentsOfDirectory(atPath: "/proc/self/task").count) ?? 0
        if let status = try? String(contentsOfFile: "/proc/self/status", encoding: .utf8),
           let line = status.split(separator: "\n").first(where: { $0.hasPrefix("VmRSS:") }),
           let kilobytes = Double(line.split(separator: " ").dropFirst().first ?? "") {
            out.footprintMB = kilobytes / 1024
        }
        #endif
        return out
    }
    var description: String { "fds=\(descriptors) threads=\(threads) footprint=\(String(format: "%.0f", footprintMB))MB" }
}

func qaFiles(_ url: URL) -> (files: Int, bytes: Int) {
    var files = 0, bytes = 0
    if let walker = FileManager.default.enumerator(at: url, includingPropertiesForKeys: [.fileSizeKey]) {
        for case let file as URL in walker {
            if let size = try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize { files += 1; bytes += size }
        }
    }
    return (files, bytes)
}

let qaSoak = ProcessInfo.processInfo.environment["QA_SOAK"] == "1"

@Suite(.serialized) @MainActor struct QASoak {
    /// Typing: `edits` changes of the text, each previewed when the typing pauses, as the editor does it.
    func typing(edits: Int, pauseEvery: Int) async throws -> (before: QAHeld, after: QAHeld, storeTables: Int, storeBytes: Int, engineCalls: Int, results: Int) {
        let scratch = try QAScratch()
        let instance = try await scratch.engine.open(.memory, options: scratch.options)
        let session = try instance.newSession()
        _ = await session.run("CREATE TABLE t AS SELECT range AS i, repeat('x', 50) AS s FROM range(200000)", onProgress: nil)
        let controller = LiveQueryController(syntax: scratch.engine.syntax, scheduler: MainQueueScheduler(), policy: .patient, debounce: 0.002)
        var held: ResultHandle?
        var results = 0
        controller.onStateChange = { state in
            // As the tab does: the handle is the tab's, the one before it is disposed of.
            if case .result(let handle, _, _) = state, held !== handle { held?.dispose(); held = handle; results += 1 }
        }
        controller.attach(session: session)
        let before = QAHeld.now()
        for edit in 0..<edits {
            let text = "SELECT i, s FROM t WHERE i % \(edit % 97 + 2) = 0 ORDER BY i DESC"
            controller.update(statement: scratch.engine.syntax.statements(in: text).first, cursor: (text as NSString).length)
            if edit % pauseEvery == pauseEvery - 1 {
                try await Task.sleep(nanoseconds: 8_000_000)
                await controller.settle()
            } else {
                await Task.yield()
            }
        }
        try await Task.sleep(nanoseconds: 50_000_000)
        await controller.settle()
        held?.dispose(); held = nil
        controller.attach(session: nil)
        // The janitor drops tables behind the statements.
        try await Task.sleep(nanoseconds: 500_000_000)
        let tables = await session.run("SELECT count(*) FROM duckdb_tables() WHERE database_name = '__duckdb_app_results'", onProgress: nil)
        var count = -1
        if case .result(let handle) = tables.status { count = Int(try await handle.page(offset: 0, count: 1).text(row: 0, column: 0) ?? "") ?? -1; handle.dispose() }
        let bytes = instance.resultStoreByteSize
        let after = QAHeld.now()
        let calls = controller.engineCalls
        await instance.close()
        return (before, after, count, bytes, calls, results)
    }

    @Test func aThousandRapidEditsLeaveNothingBehind() async throws {
        let outcome = try await typing(edits: 1_000, pauseEvery: 7)
        print("QA soak 1,000 edits: before \(outcome.before) after \(outcome.after) store tables \(outcome.storeTables) bytes \(outcome.storeBytes) engine calls \(outcome.engineCalls) results \(outcome.results)")
        #expect(outcome.results > 50)
        // Only the table of the question itself may be there.
        #expect(outcome.storeTables <= 2)
        #expect(outcome.storeBytes < 64 << 20)
        // (Descriptors and threads are the whole process's: other suites run beside this one.
        // They are compared in the long versions, which are run by themselves.)
    }

    @Test(.enabled(if: qaSoak)) func tenThousandPreviewsLeaveNothingBehind() async throws {
        let outcome = try await typing(edits: 30_000, pauseEvery: 3)
        print("QA soak 30,000 edits: before \(outcome.before) after \(outcome.after) store tables \(outcome.storeTables) bytes \(outcome.storeBytes) engine calls \(outcome.engineCalls) results \(outcome.results)")
        #expect(outcome.results >= 9_000)
        #expect(outcome.storeTables <= 2)
        #expect(outcome.after.descriptors <= outcome.before.descriptors + 2)
        #expect(outcome.after.footprintMB < outcome.before.footprintMB + 400)
        #expect(outcome.storeBytes < 64 << 20)
    }

    /// Edit and run, over and over, in a window as the app makes it.
    @Test(.enabled(if: qaSoak)) func twoThousandEditRunCyclesLeaveNothingBehind() async throws {
        let scratch = try QAScratch()
        let file = scratch.file("soak.duckdb")
        let model = try await scratch.window(.file(file), persistent: true)
        await qaRun(model, "CREATE TABLE t AS SELECT range AS i, repeat('x', 50) AS s FROM range(200000)")
        let before = QAHeld.now()
        var samples: [String] = []
        for cycle in 0..<2_000 {
            await qaRun(model, "SELECT i, s FROM t WHERE i % \(cycle % 97 + 2) = 0")
            if cycle % 500 == 499 { samples.append("\(cycle + 1): \(QAHeld.now()) store=\(model.instance?.resultStoreByteSize ?? -1) budget=\(model.resultBudget.usedBytes) entries=\(model.selectedTab?.history.entries.count ?? -1)") }
        }
        let after = QAHeld.now()
        print("QA soak 2,000 runs: before \(before) after \(after)\n  " + samples.joined(separator: "\n  "))
        print("  result stores on disk: \(qaFiles(scratch.directory.appendingPathComponent("results")))")
        #expect(model.selectedTab?.history.entries.count == 50)
        #expect(after.descriptors <= before.descriptors + 2)
        #expect(after.footprintMB < before.footprintMB + 500)
        await model.close()
        // What the next launch finds: at most the 50 entries the tab kept.
        let again = try await scratch.window(.file(file), persistent: true)
        let kept = try await again.instance?.persistedResults() ?? []
        print("  kept after relaunch: \(kept.count), store bytes \(again.instance?.resultStoreByteSize ?? -1)")
        let shown = Set((again.selectedTab?.history.entries ?? []).compactMap(\.persistedID))
        for extra in kept where !shown.contains(extra.id.uuidString) { print("  not in the tab's stack: \(extra.statement) [\(extra.rowCount) rows, client info \(extra.clientInfo ?? "none")]") }
        withKnownIssue("QA-05: the window's own SELECT current_database(), current_schema() is kept in the persistent store while it is asked (and for good when the app ends just then)", isIntermittent: true) {
            #expect(kept.count <= 50)
        }
        await again.close()
    }
}
