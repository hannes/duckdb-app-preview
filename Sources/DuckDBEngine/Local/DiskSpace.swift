// How much room a volume has, as the system counts it for something the person asked for.
import Foundation

enum DiskSpace {
    /// Free bytes on the volume `url` is on; `nil`: not known.
    static func available(at url: URL) -> Int64? {
        #if canImport(Darwin)
        // (An address keeps what it was told of its volume: asked through the same one, the figure would be the first one for good.)
        var url = url
        url.removeAllCachedResourceValues()
        let values = try? url.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey, .volumeAvailableCapacityKey])
        // (A volume that does not count "for important usage", such as one in another format, says 0 there: then what it says is free.)
        if let important = values?.volumeAvailableCapacityForImportantUsage, important > 0 { return important }
        return values?.volumeAvailableCapacity.map(Int64.init)
        #else
        // (Foundation on Linux has no "for important usage": what the file system says is free.)
        return ((try? FileManager.default.attributesOfFileSystem(forPath: url.path))?[.systemFreeSize] as? NSNumber)?.int64Value
        #endif
    }
}
