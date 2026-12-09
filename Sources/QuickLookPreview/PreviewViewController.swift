// The Quick Look preview extension (Contents/PlugIns/QuickLook.appex): what the Finder shows
// for a Parquet file and for a SQL file when Space is pressed. The views and the reading are
// in QuickLookViews, ParquetPreview and SQLPreview; this is only the object the system makes.
//
// There is no main(): an app extension's entry point is Foundation's NSExtensionMain (the
// linker flag `-e _NSExtensionMain` in Package.swift), which reads NSExtension from the
// bundle's Info.plist and makes the principal class named there, this one. The extension runs
// in a process of its own, in the App Sandbox (release/QuickLook.entitlements): it can read
// the one file it is shown and its own container, and nothing else.
import AppKit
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

    func preparePreviewOfFile(at url: URL, completionHandler handler: @escaping (Error?) -> Void) {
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
