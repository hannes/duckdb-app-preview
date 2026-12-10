// The Quick Look preview extension (Contents/PlugIns/QuickLook.appex): what the Finder shows
// for a Parquet file, a SQL file and a DuckDB or SQLite database when Space is pressed. The
// views and the reading are in QuickLookViews, ParquetPreview, SQLPreview and
// DatabasePreview, and so is all that this object does (PreviewHostViewController): this is
// only the object the system makes, the watch on what a reading takes, and the log.
//
// There is no main(): an app extension's entry point is Foundation's NSExtensionMain (the
// linker flag `-e _NSExtensionMain` in Package.swift), which reads NSExtension from the
// bundle's Info.plist and makes the principal class named there, this one. The extension runs
// in a process of its own, in the App Sandbox (release/QuickLook.entitlements): it can read
// the one file it is shown and its own container, and nothing else.
import AppKit
import PreviewSupport
import QuickLookUI
import QuickLookViews
import os

private let log = Logger(subsystem: "org.duckdb.DuckDB.QuickLook", category: "preview")

@objc(PreviewViewController)
final class PreviewViewController: PreviewHostViewController, QLPreviewingController {
    /// What a reading takes of this process is watched (PreviewGuard): one that takes more memory than a preview
    /// may and cannot be stopped, or that is still running after its caller gave up on it, ends the process. The
    /// system then shows its own plain preview for that file and starts a new process for the next one.
    private static let guarded: Void = {
        PreviewGuard.install(.init { reason in
            log.error("a reading could not be stopped (\(reason.rawValue, privacy: .public)): the preview's process ends")
            _exit(0)
        })
    }()

    func preparePreviewOfFile(at url: URL, completionHandler handler: @escaping (Error?) -> Void) {
        _ = Self.guarded
        let started = Date()
        prepare(url) { line in
            // (No name, no content in the log: only how it went, and how large the view is that shows it.)
            let ms = Int((Date().timeIntervalSince(started) * 1000).rounded())
            let size = self.view.bounds.size
            log.notice("\(line, privacy: .public), \(ms) ms, \(Int(size.width)) x \(Int(size.height)) points\(self.isCompact ? ", the short overview" : "", privacy: .public)")
            handler(nil)
        }
    }
}
