// The app's own folders under Library (Application Support and Caches): query texts, kept results, scratch
// databases, unpacked archives and the model are in them. They are the person's and nobody else's on the machine.
// The Library folder of a home is closed to others as macOS makes it; a home that was moved, restored or is on a
// volume that keeps no such thing may be open, and then these folders are what stands between.
import Foundation

public enum PrivateFolder {
    /// Makes the folder if it is not there, for its owner only; one that is there and is the user's own loses what
    /// it grants to others. Nothing is done to what is not a folder, or is somebody else's. `false`: it could not
    /// be made or closed.
    @discardableResult
    public static func keep(_ folder: URL) -> Bool {
        var status = stat()
        if lstat(folder.path, &status) != 0 {
            guard (try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])) != nil else { return false }
            // (Folders made on the way to it are the system's kind, Application Support and Caches: as the system makes them.)
            return chmod(folder.path, 0o700) == 0
        }
        guard (status.st_mode & S_IFMT) == S_IFDIR, status.st_uid == getuid() else { return false }
        if status.st_mode & 0o077 == 0 { return true }
        return chmod(folder.path, status.st_mode & 0o7700) == 0
    }
}
