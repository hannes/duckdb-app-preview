// What the app is called: DuckDB, in everything a person sees and in what the app writes (the
// bundle and its executable, the marks of its lines in a shell's startup file, TERM_PROGRAM).
// The same word is in what state hangs on: the bundle identifier org.duckdb.DuckDB and the
// folders under Application Support and Caches.
import Foundation

public enum AppIdentity {
    /// The name in menus, alerts and settings.
    public static let name = "DuckDB"
    /// The bundle's file name.
    public static let bundleName = "DuckDB.app"

    /// "0.1.0 (18)": the app's own version and, in brackets, its build: the running number an
    /// update is recognised by (CFBundleShortVersionString and CFBundleVersion). The version
    /// is the app's, not the version of the DuckDB inside (which it was up to build 2.0.1.17,
    /// when the build was that version and a counter).
    public static func versionAndBuild(version: String?, build: String?) -> String {
        let version = version.flatMap { $0.isEmpty ? nil : $0 } ?? "?"
        guard let build, !build.isEmpty, build != version else { return version }
        return "\(version) (\(build))"
    }

    /// "DuckDB.app 0.1.0 (18), with DuckDB 2.0.1 inside": what the app says it is, wherever it
    /// says so in full: the app by its bundle's name, since the DuckDB inside has the same
    /// word and a version of its own. The two versions are independent; without a DuckDB
    /// version (a build that does not record one) only the app's is said.
    public static func versionLine(version: String?, build: String?, duckdb: String?) -> String {
        let app = "\(bundleName) \(versionAndBuild(version: version, build: build))"
        guard let duckdb, !duckdb.isEmpty else { return app }
        return app + ", with DuckDB \(duckdb.hasPrefix("v") ? String(duckdb.dropFirst()) : duckdb) inside"
    }
}
