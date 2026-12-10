// What a preview's reading may take of the process it runs in, watched from beside it.
//
// The limits each reading has of its own (DuckDB's memory limit, the time after which it is
// interrupted, how long its caller waits) do not hold everywhere: DuckDB keeps a file's
// catalog in memory outside its memory limit, and opening a database cannot be interrupted. A
// database file made for it took 8 GB within the eight seconds its caller waited, and its
// thread went on after that for as long as the file was large.
//
// So while a reading runs, the process's own footprint and the reading's time are looked at
// every twentieth of a second. Over the footprint the reading is interrupted (which ends a
// statement, and SQLite's reading of a schema); a reading that does not end then, or that is
// still running some time after its caller gave up on it, cannot be stopped by any means the
// library has, and the process is ended. That is the Quick Look extension's process: the
// system starts a new one for the next file and shows its own plain preview for this one.
//
// Nothing of this happens in a process that did not ask for it (`install`): the app and the
// tests read previews without it.
import Foundation
#if canImport(Darwin)
import Darwin
#endif

public enum PreviewGuard {
    public enum Reason: String, Sendable {
        /// The footprint stayed over its limit after the reading was interrupted.
        case memory
        /// The reading was still running after its time, its caller's wait and the time it is left to end by itself.
        case time
    }

    public struct Policy: Sendable {
        /// The most the process may hold while a reading runs, in bytes.
        public var footprintBytes: Int
        /// How long the footprint may stay over the limit after the reading was interrupted.
        public var stopSeconds: Double
        /// How long a reading may go on after its caller gave up on it.
        public var lingerSeconds: Double
        /// Ends the process. Called once, from the guard's thread; it does not return.
        public var end: @Sendable (Reason) -> Void

        public init(footprintBytes: Int = PreviewGuard.usualFootprint(), stopSeconds: Double = 0.25, lingerSeconds: Double = 2, end: @escaping @Sendable (Reason) -> Void) {
            self.footprintBytes = footprintBytes
            self.stopSeconds = stopSeconds
            self.lingerSeconds = lingerSeconds
            self.end = end
        }
    }

    /// Two gigabytes, and no more than a quarter of the Mac's memory. Measured with the previews as they are: a DuckDB
    /// database of 5,000 tables of twelve columns takes 150 MB, one of 20,000 tables of fifty columns 1.3 GB (a
    /// million columns: DuckDB holds the whole catalog of a file it opens), 1.2 GB of rows in two tables 20 MB.
    public static func usualFootprint(physicalMemory: UInt64 = ProcessInfo.processInfo.physicalMemory) -> Int {
        Int(min(UInt64(2) << 30, max(UInt64(256) << 20, physicalMemory / 4)))
    }

    /// One reading, from before its thread starts until that thread is done.
    public final class Reading: @unchecked Sendable {
        fileprivate let deadline: Date?
        fileprivate let interrupt: @Sendable () -> Void
        private let lock = NSLock()
        private var over = false
        fileprivate init(deadline: Date?, interrupt: @escaping @Sendable () -> Void) {
            self.deadline = deadline
            self.interrupt = interrupt
        }
        /// The reading was interrupted because the process held more than it may.
        public var wasOverMemory: Bool { lock.lock(); defer { lock.unlock() }; return over }
        fileprivate func markOver() { lock.lock(); over = true; lock.unlock() }
    }

    private static let lock = NSLock()
    nonisolated(unsafe) private static var policy: Policy?
    nonisolated(unsafe) private static var readings: [ObjectIdentifier: Reading] = [:]
    nonisolated(unsafe) private static var overSince: Date?
    nonisolated(unsafe) private static var ended = false

    /// From now on the readings of this process are watched. Once; a second call changes the policy.
    public static func install(_ new: Policy) {
        lock.lock()
        let first = policy == nil
        policy = new
        lock.unlock()
        guard first else { return }
        let thread = Thread {
            while true {
                Thread.sleep(forTimeInterval: 0.05)
                look()
            }
        }
        thread.name = "preview-guard"
        thread.start()
    }

    public static var isInstalled: Bool { lock.lock(); defer { lock.unlock() }; return policy != nil }
    /// A reading that is watched has not ended yet.
    public static var isReading: Bool { lock.lock(); defer { lock.unlock() }; return !readings.isEmpty }

    /// A reading begins. `seconds`: its own time and its caller's wait together; `interrupt` ends what it is doing
    /// where the library can (safe from any thread, and to call more than once).
    public static func begin(most seconds: Double, interrupt: @escaping @Sendable () -> Void) -> Reading {
        lock.lock()
        defer { lock.unlock() }
        let reading = Reading(deadline: policy.map { Date().addingTimeInterval(seconds + $0.lingerSeconds) }, interrupt: interrupt)
        if policy != nil { readings[ObjectIdentifier(reading)] = reading }
        return reading
    }

    /// The reading's thread is done with it.
    public static func end(_ reading: Reading) {
        lock.lock()
        readings[ObjectIdentifier(reading)] = nil
        if readings.isEmpty { overSince = nil }
        lock.unlock()
    }

    private static func look() {
        lock.lock()
        guard let policy, !ended, !readings.isEmpty else { lock.unlock(); return }
        let running = Array(readings.values)
        let now = Date()
        var reason: Reason?
        var interrupts: [Reading] = []
        if running.contains(where: { $0.deadline.map { now >= $0 } ?? false }) {
            reason = .time
        } else if isOver(policy.footprintBytes) {
            let since = overSince ?? now
            overSince = since
            if now.timeIntervalSince(since) >= policy.stopSeconds { reason = .memory } else { interrupts = running }
        } else {
            overSince = nil
        }
        if reason != nil { ended = true }
        lock.unlock()
        for reading in interrupts {
            reading.markOver()
            reading.interrupt()
        }
        if let reason { policy.end(reason) }
    }

    /// The process holds more than `limit`, or is about to hold more than the system lets it (where the system
    /// says how much that is; for an ordinary process it does not).
    private static func isOver(_ limit: Int) -> Bool {
        guard let info = taskInfo() else { return false }
        if info.footprint > limit { return true }
        return info.remaining > 0 && info.remaining < 64 << 20
    }

    /// What the process holds, as the system counts it against the process (`phys_footprint`); 0 when it cannot be asked.
    public static func footprint() -> Int { taskInfo()?.footprint ?? 0 }

    private static func taskInfo() -> (footprint: Int, remaining: Int)? {
        #if canImport(Darwin)
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) }
        }
        guard result == KERN_SUCCESS else { return nil }
        return (Int(clamping: info.phys_footprint), Int(clamping: info.limit_bytes_remaining))
        #else
        return nil
        #endif
    }
}
