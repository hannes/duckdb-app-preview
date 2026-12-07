// Paths as the kernel has them.
import Darwin
import Foundation

public enum Paths {
    /// The path with symbolic links resolved (/var -> /private/var); the path itself when it
    /// cannot be resolved.
    public static func canonical(_ path: String) -> String {
        guard let resolved = realpath(path, nil) else { return path }
        defer { free(resolved) }
        return String(cString: resolved)
    }
}
