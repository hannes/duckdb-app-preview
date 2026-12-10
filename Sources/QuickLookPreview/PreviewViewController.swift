// The Quick Look preview extension (Contents/PlugIns/QuickLook.appex): what the Finder shows
// for a Parquet file, a SQL file and a DuckDB or SQLite database when Space is pressed. The
// views and the reading are in QuickLookViews, ParquetPreview, SQLPreview and
// DatabasePreview; this is only the object the system makes.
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
final class PreviewViewController: NSViewController, QLPreviewingController {
    private var content: NSViewController?

    override func loadView() {
        view = NSView(frame: NSRect(x: 0, y: 0, width: 900, height: 560))
    }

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
        // (No name, no content in the log: only how it went.)
        func ms() -> Int { Int((Date().timeIntervalSince(started) * 1000).rounded()) }
        switch PreviewKind.of(url) {
        case .parquet:
            let controller = ParquetPreviewViewController()
            put(controller)
            controller.preview(url) {
                if let table = controller.shown {
                    log.notice("table: \(table.rows.count) rows, \(table.columns.count) of \(table.columnCount) columns, \(ms()) ms")
                } else {
                    log.notice("no table, \(ms()) ms")
                }
                self.finish(controller, handler)
            }
        case .database:
            let controller = DatabasePreviewViewController()
            put(controller)
            controller.preview(url) {
                if let document = controller.shown {
                    log.notice("database: \(document.summary.kind.rawValue, privacy: .public), \(document.summary.tableCount) tables, \(document.summary.viewCount) views, \(document.table?.rows.count ?? 0) rows, \(ms()) ms")
                } else {
                    log.notice("no database, \(ms()) ms")
                }
                self.finish(controller, handler)
            }
        case .sql:
            let controller = SQLPreviewViewController()
            put(controller)
            controller.preview(url) {
                if let document = controller.shown {
                    log.notice("text: \(document.statements ?? -1) statements, \(document.lines) lines, \(String(describing: document.layout), privacy: .public), \(ms()) ms")
                } else {
                    log.notice("no text, \(ms()) ms")
                }
                self.finish(controller, handler)
            }
        }
    }

    /// The preview's own controller fills this one's view.
    private func put(_ controller: NSViewController) {
        content?.view.removeFromSuperview()
        content?.removeFromParent()
        content = controller
        addChild(controller)
        controller.view.frame = view.bounds
        controller.view.autoresizingMask = [.width, .height]
        view.addSubview(controller.view)
    }

    private func finish(_ controller: NSViewController, _ handler: @escaping (Error?) -> Void) {
        if controller.preferredContentSize != .zero { preferredContentSize = controller.preferredContentSize }
        handler(nil)
    }
}
