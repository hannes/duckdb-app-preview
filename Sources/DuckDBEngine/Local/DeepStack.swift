// Room for DuckDB's own recursion. Binding and planning a statement go as deep as the statement is
// wide in places (some hundred frames for some hundred DISTINCT aggregates), and the threads of a
// queue have half a megabyte of stack: a statement that the command line client takes ended the
// process here. What hands a statement to DuckDB does it on a thread with a stack of its own size.
import Foundation

enum DeepStack {
    /// The stack of the thread `run` works on. (Address space; only what is used becomes memory.)
    static let size = 32 << 20

    /// What the thread is given, and what it gives back. (The work is let go of before the caller goes on.)
    private final class Hand<T>: @unchecked Sendable {
        var work: (() throws -> T)?
        var result: Result<T, Error>?
    }

    /// Runs `body` to its end on a thread with a deep stack, while the calling thread waits.
    static func run<T>(_ body: () throws -> T) throws -> T {
        if pthread_get_stacksize_np(pthread_self()) >= size { return try body() }
        let hand = Hand<T>()
        let done = DispatchSemaphore(value: 0)
        withoutActuallyEscaping(body) { body in
            hand.work = body
            let thread = Thread {
                if let work = hand.work { hand.result = Result { try work() } }
                hand.work = nil
                done.signal()
            }
            thread.stackSize = size
            thread.qualityOfService = .userInitiated
            thread.name = "org.duckdb.DuckDB.engine.deep"
            thread.start()
            done.wait()
        }
        guard let result = hand.result else { throw EngineError.closed }
        return try result.get()
    }
}
