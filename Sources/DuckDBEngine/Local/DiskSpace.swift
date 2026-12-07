// How much room a volume has, as the system counts it for something the person asked for.
import Foundation

enum DiskSpace {
    /// Free bytes on the volume `url` is on; `nil`: not known.
    static func available(at url: URL) -> Int64? {
        #if canImport(Darwin)
        return (try? url.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]))?.volumeAvailableCapacityForImportantUsage
        #else
        // (Foundation on Linux has no "for important usage": what the file system says is free.)
        return ((try? FileManager.default.attributesOfFileSystem(forPath: url.path))?[.systemFreeSize] as? NSNumber)?.int64Value
        #endif
    }
}
