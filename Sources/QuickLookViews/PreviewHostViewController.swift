// The view controller the system is given for a preview: it finds out what the file is,
// puts the fitting preview into its view and says when it is ready. The extension's own
// class (QuickLookPreview) is this one under the name the system looks for; it is here, in
// the library, so that the tests and the check program host a preview exactly as the
// extension does, in a view of any size.
//
// The size is not this controller's to say, nor the preview's inside it. Neither sets a
// preferredContentSize: AppKit holds a controller's view to that size whatever the size of
// what shows it. A preview that asked for 900 by 560 points was that large inside the
// Finder's preview pane of 200, and the pane showed the lower left corner of it: for a
// database with a few tables, the empty end of the list. The view is as large as the one
// who shows it makes it, and the preview inside adapts (PreviewSizing).
import AppKit
import DatabasePreview
import ParquetPreview
import PreviewSupport
import SQLPreview

open class PreviewHostViewController: NSViewController {
    public private(set) var content: NSViewController?
    /// For the check program and the tests: another place for the readers' scratch folders
    /// than the process's temporary directory.
    public var scratchRoot: URL?
    /// Reads on the thread that asks, and `done` is called before `prepare` returns: for
    /// the tests, which have no run loop to come back on.
    public var readsInline = false

    open override func loadView() {
        view = NSView(frame: NSRect(x: 0, y: 0, width: 900, height: 560))
    }

    /// Reads the file off the main thread and shows the preview that fits it. `done` is
    /// called on the main thread when the view is ready, laid out for the size it has, with
    /// a line for the log: counts, never a name or content.
    public func prepare(_ url: URL, done: @escaping (String) -> Void) {
        if readsInline {
            done(prepareInline(url))
            return
        }
        switch PreviewKind.of(url) {
        case .parquet:
            let controller = ParquetPreviewViewController()
            if let scratchRoot { controller.scratchRoot = scratchRoot }
            put(controller)
            controller.preview(url) {
                self.settle()
                done(controller.shown.map { "table: \($0.rows.count) rows, \($0.columns.count) of \($0.columnCount) columns" } ?? "no table")
            }
        case .database:
            let controller = DatabasePreviewViewController()
            if let scratchRoot { controller.scratchRoot = scratchRoot }
            put(controller)
            controller.preview(url) {
                self.settle()
                done(controller.shown.map { "database: \($0.summary.kind.rawValue), \($0.summary.tableCount) tables, \($0.summary.viewCount) views, \($0.table?.rows.count ?? 0) rows" } ?? "no database")
            }
        case .sql:
            let controller = SQLPreviewViewController()
            put(controller)
            controller.preview(url) {
                self.settle()
                done(controller.shown.map { "text: \($0.statements ?? -1) statements, \($0.lines) lines, \(String(describing: $0.layout))" } ?? "no text")
            }
        }
    }

    private func prepareInline(_ url: URL) -> String {
        let line: String
        switch PreviewKind.of(url) {
        case .parquet:
            let controller = ParquetPreviewViewController()
            put(controller)
            controller.show(ParquetPreview.read(url, scratchRoot: scratchRoot ?? controller.scratchRoot, limits: controller.limits))
            line = controller.shown == nil ? "no table" : "table"
        case .database:
            let controller = DatabasePreviewViewController()
            if let scratchRoot { controller.scratchRoot = scratchRoot }
            controller.readsInline = true
            put(controller)
            let outcome = DatabasePreview.read(url, scratchRoot: controller.scratchRoot, limits: controller.limits)
            var definition: Result<SQLPreviewDocument, SQLPreviewError>?
            if case .success(let document) = outcome, let selected = document.selected, document.table == nil, let text = document.summary.entries[selected].definition {
                definition = SQLPreview.read(text: text)
            }
            controller.show(outcome, file: url, definition: definition)
            line = controller.shown == nil ? "no database" : "database"
        case .sql:
            let controller = SQLPreviewViewController()
            put(controller)
            controller.show(SQLPreview.read(url, limits: controller.limits), name: url.lastPathComponent)
            line = controller.shown == nil ? "no text" : "text"
        }
        settle()
        return line
    }

    /// What the short overview says, whichever preview it is of.
    public var compact: CompactContent? {
        (content as? ParquetPreviewViewController)?.compact ?? (content as? DatabasePreviewViewController)?.compact ?? (content as? SQLPreviewViewController)?.compact
    }

    /// The short overview is what shows now.
    public var isCompact: Bool {
        (content as? ParquetPreviewViewController)?.isCompact ?? (content as? DatabasePreviewViewController)?.isCompact ?? (content as? SQLPreviewViewController)?.isCompact ?? false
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

    /// Before the system is told that the preview is ready: everything is where it belongs
    /// for the size the view has now, so that whatever is shown first is the preview and not
    /// a view that has yet to be laid out.
    private func settle() {
        content?.view.frame = view.bounds
        view.layoutSubtreeIfNeeded()
        view.needsDisplay = true
    }

    // MARK: pictures

    /// The hosted preview at a size, as PNG: for pictures and the tests. Nothing is done
    /// for the picture that the system would not do: the view is given its size, laid out
    /// and drawn once. Needs no screen.
    public func png(size: NSSize, appearance: NSAppearance.Name) -> Data? {
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.borderless], backing: .buffered, defer: true)
        window.appearance = NSAppearance(named: appearance)
        window.backgroundColor = .windowBackgroundColor
        window.contentViewController = self
        window.setContentSize(size)
        view.layoutSubtreeIfNeeded()
        RunLoop.current.run(until: Date().addingTimeInterval(0.05))
        view.layoutSubtreeIfNeeded()
        guard let frame = window.contentView?.superview ?? window.contentView, let rep = frame.bitmapImageRepForCachingDisplay(in: frame.bounds) else { return nil }
        // (The window's own ground behind the view, as the panel is behind it in Quick Look.)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        window.effectiveAppearance.performAsCurrentDrawingAppearance {
            NSColor.windowBackgroundColor.setFill()
            NSRect(origin: .zero, size: frame.bounds.size).fill()
        }
        NSGraphicsContext.restoreGraphicsState()
        frame.cacheDisplay(in: frame.bounds, to: rep)
        return rep.representation(using: .png, properties: [:])
    }
}
