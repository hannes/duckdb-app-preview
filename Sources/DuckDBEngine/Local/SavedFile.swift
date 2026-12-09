// A database that was written beside its place is put into it.
import Foundation

enum SavedFile {
    // For tests: a destination whose rename is to fail, as a full or failing disk would make it.
    private static let lock = NSLock()
    nonisolated(unsafe) private static var failing: Set<String> = []
    static func failRename(onto destination: URL, _ fails: Bool) {
        lock.withLock { if fails { failing.insert(destination.path) } else { failing.remove(destination.path) } }
    }

    /// The process that has `file` locked the way DuckDB locks a database it has open; `nil` when none has (or
    /// there is no such file). Only another process is ever named: the locks of this one are its own, and
    /// which files this one has open the engine knows. To be asked only of a file that no instance of this
    /// process has: closing the descriptor this looks through lets go of every such lock the process holds on it.
    static func holder(of file: URL) -> pid_t? {
        let descriptor = open(file.path, O_RDONLY | O_CLOEXEC)
        guard descriptor >= 0 else { return nil }
        defer { close(descriptor) }
        var probe = flock(l_start: 0, l_len: 0, l_pid: 0, l_type: Int16(F_WRLCK), l_whence: Int16(SEEK_SET))
        guard fcntl(descriptor, F_GETLK, &probe) == 0, probe.l_type != Int16(F_UNLCK) else { return nil }
        return probe.l_pid
    }

    /// `staging` into the place of `destination`, in one step: what was there is there until the new file is,
    /// and nothing is removed first. The log of the file that was there is not the new one's (DuckDB would read
    /// "<file>.wal" into it): it is set aside before the step, put back if the step fails, and removed after it.
    /// A log of the new file's own (a save leaves none, a copy of a scratch database may have one) goes into
    /// its place just before the file does.
    static func place(_ staging: URL, onto destination: URL) throws {
        let manager = FileManager.default
        let log = destination.path + ".wal", newLog = staging.path + ".wal"
        let aside = destination.deletingLastPathComponent().appendingPathComponent(".\(destination.lastPathComponent).\(UUID().uuidString).replaced.wal").path
        let hadLog = manager.fileExists(atPath: log), hasLog = manager.fileExists(atPath: newLog)
        if hadLog { try manager.moveItem(atPath: log, toPath: aside) }
        var placedLog = false
        do {
            if lock.withLock({ failing.contains(destination.path) }) { throw CocoaError(.fileWriteUnknown) }
            if hasLog { try manager.moveItem(atPath: newLog, toPath: log); placedLog = true }
            guard rename(staging.path, destination.path) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        } catch {
            if placedLog { try? manager.moveItem(atPath: log, toPath: newLog) }
            if hadLog { try? manager.moveItem(atPath: aside, toPath: log) }
            throw error
        }
        if hadLog { try? manager.removeItem(atPath: aside) }
    }
}
