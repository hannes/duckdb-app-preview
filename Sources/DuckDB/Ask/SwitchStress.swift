// `DuckDB --render-shots <dir> --ask --only switch --home <dir> --cli <duckdb>`: the mode
// switch (Ask | SQL | Terminal) driven hard, as a check and not for pictures. A window on a
// database in memory and one on a file, with results present, with and without a question
// that is being worked on: Ask and SQL in turn 200 times, then the three-way round with the
// terminal, whose client is also killed under the window while it is typed to. After every
// switch the window must be there, open and unchanged in number; and three wires are laid for
// what could make an app go away without a crash report: a SIGPIPE is counted, a call of
// terminate: is written down with where it came from and not followed, and an exit() that
// the scene did not make itself prints where it came from.
import AppKit
import Assistant
import DuckDBEngine
import LauncherCore
import Workbench

nonisolated(unsafe) private var brokenPipes: Int32 = 0
nonisolated(unsafe) private var exitIsExpected = false

@MainActor
enum SwitchStress {
    private static var terminations: [String] = []

    private static func layWires() {
        signal(SIGPIPE) { _ in brokenPipes += 1 }
        if let method = class_getInstanceMethod(NSApplication.self, #selector(NSApplication.terminate(_:))) {
            let noted: @convention(block) (NSApplication, Any?) -> Void = { _, _ in
                MainActor.assumeIsolated { terminations.append(Thread.callStackSymbols.prefix(14).joined(separator: "\n    ")) }
            }
            method_setImplementation(method, imp_implementationWithBlock(noted))
        }
        atexit {
            guard !exitIsExpected else { return }
            print("switch stress: exit() was called from\n    " + Thread.callStackSymbols.prefix(14).joined(separator: "\n    "))
            fflush(stdout)
        }
    }

    private static func check(_ controller: DatabaseWindowController, _ coordinatorWindows: Int, _ what: String) throws {
        guard !controller.isClosedForState, controller.window.isVisible, NSApp.windows.filter({ $0.isVisible && $0.contentViewController != nil }).count >= coordinatorWindows else {
            throw Shots.Failure(description: "switch stress: after \(what) the window is \(controller.isClosedForState ? "closed" : "not on screen")")
        }
        guard terminations.isEmpty else { throw Shots.Failure(description: "switch stress: terminate: was called after \(what), from\n    \(terminations[0])") }
        guard brokenPipes == 0 else { throw Shots.Failure(description: "switch stress: SIGPIPE arrived after \(what)") }
    }

    private static func settle(_ controller: DatabaseWindowController, _ mode: WindowMode) async throws {
        do {
            try await Shots.wait("the window to be in \(mode)", timeout: 30) { controller.machine.mode == mode && !controller.machine.isSwitching }
        } catch {
            throw Shots.Failure(description: "switch stress: the window did not come to \(mode): it is in \(controller.machine.mode)\(controller.machine.isSwitching ? ", switching to \(controller.targetModeForState)" : ""), database \(controller.model.phase), terminal \(controller.terminal == nil ? "none" : (controller.terminalIsRunning ? "running" : "ended")), closed \(controller.isClosedForState)")
        }
    }

    static func run(_ options: Shots.Options, window: (MockAssistant, DatabaseLocation) async throws -> DatabaseWindowController) async throws {
        layWires()
        let file = options.home.appendingPathComponent("switch-stress.duckdb")
        try? FileManager.default.removeItem(at: file)
        var switches = 0
        for (name, location) in [("a database in memory", DatabaseLocation.memory), ("a database file", .file(file))] {
            let controller = try await window(MockAssistant.demo(), location)
            let conversation = controller.model.ask
            // Results on both sides: an answer with its rows, and a run in the SQL editor.
            _ = conversation.ask("What is our revenue by country?")
            await conversation.waitUntilIdle()
            controller.chooseSegmentForChecks(1)
            controller.queryArea.editor?.text = "SELECT * FROM orders LIMIT 500;"
            controller.runStatement(nil)
            await controller.model.selectedTab?.waitForRun()
            try check(controller, 1, "the set-up on \(name)")

            for running in [false, true] {
                if running {
                    controller.chooseSegmentForChecks(0)
                    _ = conversation.ask("How many pairs of numbers share a remainder?")
                    try await Shots.wait("the question to be worked on") { conversation.isRunning }
                }
                for round in 0..<200 {
                    controller.chooseSegmentForChecks(round % 2 == 0 ? 1 : 0)
                    switches += 1
                    // Mostly at once, as fast clicks are; now and then the run loop turns (layout, drawing, the model's events).
                    if round % 7 == 0 { await Shots.pause(0.02) } else if round % 3 == 0 { await Task.yield() }
                    try check(controller, 1, "switch \(round + 1) between Ask and SQL on \(name)\(running ? " while a question runs" : "")")
                }
                if running {
                    conversation.cancel()
                    await conversation.waitUntilIdle()
                    try check(controller, 1, "cancelling the question on \(name)")
                }
            }

            // The round of three. The terminal's client is started and ended each time; in some
            // rounds it is killed under the window, and typed to before and after that.
            for round in 0..<24 {
                for segment in [1, 2, 0, 2, 1, 0] {
                    print("switch stress: round \(round + 1), segment \(segment)")
                    controller.chooseSegmentForChecks(segment)
                    switches += 1
                    let mode: WindowMode = segment == 2 ? .terminal : .editor
                    // (Every other time without waiting for the switch to end: the click that comes too early is refused, not queued.)
                    if round % 2 == 0 || segment == 2 { try await settle(controller, mode) } else { await Shots.pause(0.03); try await Shots.wait("the switch to end", timeout: 30) { !controller.machine.isSwitching } }
                    if segment == 2, controller.machine.mode == .terminal, let terminal = controller.terminal {
                        terminal.writeForChecks("SELECT 42;\n")
                        if round % 3 == 0, let child = terminal.childForChecks {
                            kill(child, SIGKILL)
                            for _ in 0..<20 { terminal.writeForChecks("SELECT 'to nobody';\n") }
                            await Shots.pause(0.05)
                            for _ in 0..<20 { terminal.writeForChecks("SELECT 'to nobody';\n") }
                        }
                    }
                    try check(controller, 1, "segment \(segment) in round \(round + 1) of three on \(name)")
                }
            }
            try await settle(controller, .editor)
            try await Shots.wait("the database to be open again", timeout: 30) { controller.model.phase == .open }
            // Everything is still there and works.
            guard conversation.turns.first?.state == .finished, controller.model.tabs.first?.text.hasPrefix("SELECT * FROM orders") == true else {
                throw Shots.Failure(description: "switch stress: the conversation or the query tab of \(name) is not as it was")
            }
            print("switch stress: \(name): the window is as it was")
            controller.closeChoice = .discard
            controller.confirmClose()
            await controller.closing?.value
        }
        print("switch stress: \(switches) switches, no window closed, terminate: never called, no SIGPIPE")
        signal(SIGPIPE, SIG_IGN)
        exitIsExpected = true
    }
}
