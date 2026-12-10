// The text view of the SQL editor and its gutter. A plain NSTextView on TextKit 1 (colouring
// with temporary attributes was measured ten times faster there than on TextKit 2), lines
// not wrapped. What its keys do is decided in Workbench (EditorCommands, CompletionController);
// this file hands the keys over and draws: the line of the cursor, the marks under errors with
// their messages, the line numbers and the bar beside the current statement.
import AppKit
import Workbench

/// What the text view asks its controller.
@MainActor protocol EditorTextViewCommands: AnyObject {
    /// A key while the list of suggestions is open. True when the list took it.
    func editorHandleCompletionKey(_ key: EditorTextView.CompletionKey) -> Bool
    /// ⌃Space, Esc, F5: open the list (or close it).
    func editorToggleCompletion()
    func editorRun(_ scope: RunScope)
    /// Characters were typed (`inserted`) or deleted (`nil`) by the keyboard: what follows in
    /// textDidChange is typing, not a paste or an undo.
    func editorWillType(_ inserted: String?)
    func editorDidResignFirstResponder()
    /// ⌃⌘↓ (inwards) and ⌃⌘↑ (outwards): the part of the statement that is previewed.
    func editorNarrowPreview(_ inwards: Bool)
    /// Esc with no list open: true when it was used (to go back to the whole statement).
    func editorCancel() -> Bool
    /// The pointer is over this character (`nil`: over none), with or without ⌘ held.
    func editorPointerMoved(to character: Int?, command: Bool)
    /// ⌘-click on this character: true when it chose a part to preview (the cursor stays).
    func editorCommandClick(at character: Int) -> Bool
    /// Files were dropped at this place in the text.
    func editorDropped(files: [URL], at character: Int)
    /// ⌥⌘L (the statement or selection) and ⇧⌥⌘L (the whole text): Format SQL.
    func editorFormat(_ scope: FormatScope)
    func editorNavigate(_ move: EditorTextView.Navigation)
    func editorCycleSignature(_ forward: Bool) -> Bool
    /// ⌥↩: true when the error on the cursor's line had a fix, and it was applied.
    func editorApplyErrorFix() -> Bool
    /// See `QueryEditorViewController.editorCommit(before:)`.
    func editorCommit(before typed: String) -> Bool
    /// A character was typed that may be half of a pair: the change to make instead of
    /// inserting it, or `nil` for plain typing.
    func editorPairEdit(typed: String) -> TextEdit?
    /// Backspace: the change that deletes an empty pair around the cursor, or `nil`.
    func editorPairDelete() -> TextEdit?
    /// What a double click at this character selects, or `nil` for the text view's own word.
    func editorWordRange(at character: Int) -> NSRange?
    /// ⌥ double click: select the statement there. False when there is none.
    func editorSelectStatement(at character: Int) -> Bool
    /// ⌥-click on this character: true when there was a function to describe (the cursor stays).
    func editorOptionClick(at character: Int) -> Bool
    /// ⌃⌘?: what the function under the cursor is.
    func editorQuickHelp()
    /// Backspace with the cursor at `location`: where the cursor goes instead of a character
    /// being deleted (over a line break and indentation that the formatter keeps there), or `nil`.
    func editorBackspaceMove(from location: Int) -> Int?
}

/// A mark under a piece of the text that is wrong, with DuckDB's message.
struct EditorErrorMark: Equatable {
    var range: NSRange
    var message: String

    /// What is said beside the line: the message's first line and, when DuckDB proposes something (the name it
    /// thinks was meant, the columns there are), that line after it. The place and whatever else follows stay out.
    static func beside(_ message: String) -> String {
        let lines = message.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
        guard let first = lines.first else { return message }
        guard let proposal = lines.dropFirst().first(where: { $0.hasPrefix("Did you mean ") || $0.hasPrefix("Candidate ") }) else { return first }
        return first + " " + proposal
    }
}

final class EditorTextView: NSTextView {
    enum CompletionKey { case up, down, pageUp, pageDown, accept, acceptWithReturn, dismiss }
    enum Navigation { case definition, matchingBracket, nextStatement, previousStatement, expandSelection, shrinkSelection }

    weak var commands: EditorTextViewCommands?
    /// The hint beside a part of a statement (a subview): the pointer over it is not over text.
    weak var hintView: NSView?
    /// The tracking area that brings `mouseMoved` here (for the self-check of the demo).
    var hasPointerTracking: Bool { pointerArea.map { trackingAreas.contains($0) } ?? false }
    var theme = EditorTheme(dark: false) { didSet { needsDisplay = true } }
    var errorMarks: [EditorErrorMark] = [] { didSet { if errorMarks != oldValue { needsDisplay = true } } }
    /// Whether the line of the cursor is tinted (not in a view that only shows text).
    var highlightsCurrentLine = true
    /// The lines of the statement that live preview and ⌘↩ apply to get a very faint band
    /// (only where the text has more than one statement: the gutter's bar says the same).
    var statementBand: NSRange? { didSet { if statementBand != oldValue { needsDisplay = true } } }
    /// The part of the statement that is previewed instead of the whole, and the part the
    /// pointer offers: tinted where they are.
    var targetedPart: NSRange? { didSet { if targetedPart != oldValue { needsDisplay = true } } }
    var offeredPart: NSRange? { didSet { if offeredPart != oldValue { needsDisplay = true } } }

    /// A text view on TextKit 1, made explicitly: asking an NSTextView for its layout manager
    /// would do the same, but only after it was built for TextKit 2.
    static func make() -> EditorTextView {
        let storage = NSTextStorage()
        let layout = NSLayoutManager()
        layout.allowsNonContiguousLayout = true
        storage.addLayoutManager(layout)
        let container = NSTextContainer(size: NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude))
        container.widthTracksTextView = false
        container.lineFragmentPadding = 6
        layout.addTextContainer(container)
        let view = EditorTextView(frame: NSRect(x: 0, y: 0, width: 400, height: 200), textContainer: container)
        view.minSize = NSSize(width: 0, height: 0)
        view.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        view.isVerticallyResizable = true
        view.isHorizontallyResizable = true
        view.autoresizingMask = []
        view.textContainerInset = NSSize(width: 0, height: 6)
        view.isRichText = false
        view.importsGraphics = false
        view.allowsUndo = true
        view.usesFindBar = true
        view.isIncrementalSearchingEnabled = true
        view.usesFontPanel = false
        view.usesRuler = false
        // SQL is not prose.
        view.isAutomaticQuoteSubstitutionEnabled = false
        view.isAutomaticDashSubstitutionEnabled = false
        view.isAutomaticTextReplacementEnabled = false
        view.isAutomaticSpellingCorrectionEnabled = false
        view.isAutomaticTextCompletionEnabled = false
        view.isAutomaticLinkDetectionEnabled = false
        view.isAutomaticDataDetectionEnabled = false
        view.isContinuousSpellCheckingEnabled = false
        view.isGrammarCheckingEnabled = false
        view.smartInsertDeleteEnabled = false
        view.setAccessibilityLabel("SQL editor")
        // Files can be dropped on it (`acceptableDragTypes`).
        view.updateDragTypeRegistration()
        return view
    }

    // MARK: keys

    override func keyDown(with event: NSEvent) {
        let flags = event.modifierFlags.intersection([.command, .control, .option, .shift])
        if flags == .control, event.keyCode == 49 {                    // ⌃Space
            commands?.editorToggleCompletion()
            return
        }
        if flags.isEmpty, event.keyCode == 53, hasMarkedText() == false {
            // Esc: closes the list; else goes back to previewing the whole statement; else
            // (further down, as "cancel") opens the list.
            if commands?.editorHandleCompletionKey(.dismiss) == true || commands?.editorCancel() == true { return }
        }
        if flags == [.control, .shift], event.keyCode == 124 || event.keyCode == 123 {       // ⌃⇧→ / ⌃⇧←
            commands?.editorNavigate(event.keyCode == 124 ? .expandSelection : .shrinkSelection)
            return
        }
        if flags == [.control, .option], event.keyCode == 125 || event.keyCode == 126, commands?.editorCycleSignature(event.keyCode == 125) == true { return }
        if flags == .option, event.keyCode == 36, commands?.editorApplyErrorFix() == true { return }      // ⌥↩ on the line of an error
        if flags.isEmpty || flags == .shift {
            let key: CompletionKey?
            switch event.keyCode {
            case 126: key = flags.isEmpty ? .up : nil
            case 125: key = flags.isEmpty ? .down : nil
            case 116: key = .pageUp
            case 121: key = .pageDown
            case 48: key = flags.isEmpty ? .accept : nil               // Tab
            case 36, 76: key = flags.isEmpty ? .acceptWithReturn : nil // Return, Enter
            default: key = nil
            }
            if let key, hasMarkedText() == false, commands?.editorHandleCompletionKey(key) == true { return }
        }
        super.keyDown(with: event)
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard window?.firstResponder === self else { return super.performKeyEquivalent(with: event) }
        let flags = event.modifierFlags.intersection([.command, .control, .option, .shift])
        if event.keyCode == 36 || event.keyCode == 76 {
            if flags == .command { commands?.editorRun(.statementOrSelection); return true }
            if flags == [.command, .shift] { commands?.editorRun(.all); return true }
        }
        if flags == .command, event.charactersIgnoringModifiers == "/" {
            toggleComment(nil)
            return true
        }
        if event.charactersIgnoringModifiers?.lowercased() == "l", flags == [.command, .option] || flags == [.command, .option, .shift] {
            commands?.editorFormat(flags.contains(.shift) ? .all : .selectionOrStatement)
            return true
        }
        if flags.contains([.command, .control]), !flags.contains(.option), event.charactersIgnoringModifiers == "?" || event.charactersIgnoringModifiers == "/" {
            commands?.editorQuickHelp()
            return true
        }
        if flags == [.command, .control], event.charactersIgnoringModifiers?.lowercased() == "j" {
            commands?.editorNavigate(.definition)
            return true
        }
        if flags == [.command, .shift], event.charactersIgnoringModifiers == "\\" || event.charactersIgnoringModifiers == "|" {
            commands?.editorNavigate(.matchingBracket)
            return true
        }
        if flags == [.command, .option], event.keyCode == 125 || event.keyCode == 126 {
            commands?.editorNavigate(event.keyCode == 125 ? .nextStatement : .previousStatement)
            return true
        }
        if flags == [.command, .control], event.keyCode == 125 || event.keyCode == 126 {
            commands?.editorNarrowPreview(event.keyCode == 125)
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    /// Esc and F5 arrive here (NSTextView's own completion): the editor's list instead.
    override func complete(_ sender: Any?) {
        commands?.editorToggleCompletion()
    }

    /// Esc, where the key bindings send it as "cancel": closes the find bar when it is open,
    /// else the same as `complete`.
    override func cancelOperation(_ sender: Any?) {
        if enclosingScrollView?.isFindBarVisible == true {
            let item = NSMenuItem()
            item.tag = NSTextFinder.Action.hideFindInterface.rawValue
            performTextFinderAction(item)
            return
        }
        commands?.editorToggleCompletion()
    }

    // MARK: pointer

    private var pointerArea: NSTrackingArea?

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let pointerArea { removeTrackingArea(pointerArea) }
        let area = NSTrackingArea(rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect], owner: self, userInfo: nil)
        addTrackingArea(area)
        pointerArea = area
    }

    /// The character the point (in window coordinates) is on; `nil` beside the text.
    func character(atWindowPoint point: NSPoint) -> Int? {
        guard let layoutManager, let container = textContainer, let storage = textStorage, storage.length > 0 else { return nil }
        let origin = textContainerOrigin
        let local = convert(point, from: nil)
        let place = NSPoint(x: local.x - origin.x, y: local.y - origin.y)
        let glyph = layoutManager.glyphIndex(for: place, in: container, fractionOfDistanceThroughGlyph: nil)
        guard layoutManager.boundingRect(forGlyphRange: NSRange(location: glyph, length: 1), in: container).contains(place) else { return nil }
        return layoutManager.characterIndexForGlyph(at: glyph)
    }

    override func mouseMoved(with event: NSEvent) {
        super.mouseMoved(with: event)
        // Over the hint itself: it stays. (Only the hint: a text view on screen has subviews
        // of its own, the insertion point among them, and they must not count.)
        let local = convert(event.locationInWindow, from: nil)
        if let hintView, !hintView.isHidden, hintView.frame.insetBy(dx: -6, dy: -3).contains(local) { return }
        commands?.editorPointerMoved(to: character(atWindowPoint: event.locationInWindow), command: event.modifierFlags.contains(.command))
    }

    override func mouseExited(with event: NSEvent) {
        super.mouseExited(with: event)
        commands?.editorPointerMoved(to: nil, command: false)
    }

    override func flagsChanged(with event: NSEvent) {
        super.flagsChanged(with: event)
        guard let window, window.isKeyWindow else { return }
        let point = window.mouseLocationOutsideOfEventStream
        guard bounds.contains(convert(point, from: nil)) else { return }
        commands?.editorPointerMoved(to: character(atWindowPoint: point), command: event.modifierFlags.contains(.command))
    }

    override func mouseDown(with event: NSEvent) {
        // ⌘-click inside a part of the statement previews that part; a plain click is what it
        // always was.
        if event.modifierFlags.intersection([.command, .control, .option, .shift]) == .command,
           let character = character(atWindowPoint: event.locationInWindow), commands?.editorCommandClick(at: character) == true {
            return
        }
        if event.modifierFlags.intersection([.command, .control, .option, .shift]) == .option, let character = character(atWindowPoint: event.locationInWindow) {
            // ⌥ double click: the whole statement.
            if event.clickCount == 2, commands?.editorSelectStatement(at: character) == true { return }
            if event.clickCount == 1, commands?.editorOptionClick(at: character) == true { return }
        }
        super.mouseDown(with: event)
    }

    // MARK: files dropped on the text

    override var acceptableDragTypes: [NSPasteboard.PasteboardType] {
        var types = super.acceptableDragTypes
        if !types.contains(.fileURL) { types.append(.fileURL) }
        return types
    }

    private func droppedFiles(_ sender: NSDraggingInfo) -> [URL] {
        (sender.draggingPasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL]) ?? []
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        droppedFiles(sender).isEmpty ? super.draggingEntered(sender) : .copy
    }

    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        guard !droppedFiles(sender).isEmpty else { return super.draggingUpdated(sender) }
        // The cursor shows where the text will go.
        let place = characterIndexForInsertion(at: convert(sender.draggingLocation, from: nil))
        setSelectedRange(NSRange(location: place, length: 0))
        return .copy
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        let files = droppedFiles(sender)
        guard !files.isEmpty else { return super.performDragOperation(sender) }
        commands?.editorDropped(files: files, at: characterIndexForInsertion(at: convert(sender.draggingLocation, from: nil)))
        window?.makeFirstResponder(self)
        return true
    }

    override func insertText(_ string: Any, replacementRange: NSRange) {
        let text = (string as? String) ?? (string as? NSAttributedString)?.string
        // A row chosen in the list of suggestions is taken by the character that ends the word.
        if let text, text.utf16.count == 1, !hasMarkedText(), selectedRanges.count == 1, commands?.editorCommit(before: text) == true { return }
        // A bracket or a quote may bring its partner, wrap the selection, or step over the
        // partner that is there already.
        if let text, text.utf16.count == 1, replacementRange.location == NSNotFound, !hasMarkedText(), selectedRanges.count == 1,
           let edit = commands?.editorPairEdit(typed: text) {
            commands?.editorWillType(text)
            applyQuietly(edit)
            return
        }
        commands?.editorWillType(text ?? "")
        super.insertText(string, replacementRange: replacementRange)
        // Undo goes back word by word: what is typed behind the white space that ended a
        // word is a new step (and what the formatter did at that white space is one too).
        if let text, text == " " || text == "\t", !hasMarkedText() { breakUndoCoalescing() }
    }

    /// A double click takes a whole name (digits and underscores are part of it, a dot is
    /// not), a number, or what is between two quotes when the click is on one of them.
    override func selectionRange(forProposedRange proposedCharRange: NSRange, granularity: NSSelectionGranularity) -> NSRange {
        if granularity == .selectByWord, proposedCharRange.length == 0, let word = commands?.editorWordRange(at: proposedCharRange.location) { return word }
        return super.selectionRange(forProposedRange: proposedCharRange, granularity: granularity)
    }

    override func deleteBackward(_ sender: Any?) {
        // The line break and indentation before a clause are the formatter's, and it would
        // put them back: the key goes to the end of the word before instead of fighting it.
        if selectedRange().length == 0, selectedRanges.count == 1, !hasMarkedText(), let target = commands?.editorBackspaceMove(from: selectedRange().location) {
            setSelectedRange(NSRange(location: target, length: 0))
            return
        }
        // Between a bracket or quote and the partner it brought: both go.
        if selectedRange().length == 0, selectedRanges.count == 1, !hasMarkedText(), let edit = commands?.editorPairDelete() {
            commands?.editorWillType(nil)
            applyQuietly(edit)
            return
        }
        commands?.editorWillType(nil)
        super.deleteBackward(sender)
    }

    override func insertNewline(_ sender: Any?) {
        apply(EditorCommands.newline(in: textStorage?.mutableString ?? NSMutableString(), selection: selectedRange()))
    }

    override func insertTab(_ sender: Any?) {
        apply(EditorCommands.indent(in: textStorage?.mutableString ?? NSMutableString(), selection: selectedRange()))
    }

    override func insertBacktab(_ sender: Any?) {
        apply(EditorCommands.outdent(in: textStorage?.mutableString ?? NSMutableString(), selection: selectedRange()))
    }

    @objc func toggleComment(_ sender: Any?) {
        apply(EditorCommands.toggleComment(in: textStorage?.mutableString ?? NSMutableString(), selection: selectedRange()))
    }

    /// One change of the text as the keyboard makes it: undoable, announced to the delegate.
    func apply(_ edit: TextEdit) {
        // (Read in place: `string` would copy the whole text.)
        let current = textStorage?.mutableString.substring(with: edit.range) ?? ""
        if current == edit.replacement {
            setSelectedRange(edit.selection)
            return
        }
        // A command is one step of undo by itself, not a part of the typing around it.
        breakUndoCoalescing()
        guard shouldChangeText(in: edit.range, replacementString: edit.replacement) else { return }
        textStorage?.replaceCharacters(in: edit.range, with: edit.replacement)
        // The cursor first: what follows the change (formatting, for one) sees it where it
        // belongs, and may move it along.
        setSelectedRange(edit.selection)
        didChangeText()
        breakUndoCoalescing()
        scrollRangeToVisible(selectedRange())
    }

    /// A change made by the formatter in the wake of a keystroke: part of that keystroke's
    /// step of undo, and the view does not scroll for it.
    func applyQuietly(_ edit: TextEdit) {
        guard shouldChangeText(in: edit.range, replacementString: edit.replacement) else { return }
        textStorage?.replaceCharacters(in: edit.range, with: edit.replacement)
        // (The cursor first: what follows the change sees it where it belongs.)
        setSelectedRange(edit.selection)
        didChangeText()
    }

    override func resignFirstResponder() -> Bool {
        let resigned = super.resignFirstResponder()
        if resigned { commands?.editorDidResignFirstResponder() }
        return resigned
    }

    /// Pasted text comes as plain text, whatever was copied.
    override func readSelection(from pboard: NSPasteboard, type: NSPasteboard.PasteboardType) -> Bool {
        super.readSelection(from: pboard, type: pboard.availableType(from: [.string]) == nil ? type : .string)
    }

    // MARK: drawing

    /// The rectangle of the line the cursor is in, over the whole width, in view coordinates.
    func currentLineRect() -> NSRect? {
        guard let layoutManager, let storage = textStorage else { return nil }
        let location = selectedRange().location
        var rect: NSRect
        if location >= storage.length, layoutManager.extraLineFragmentTextContainer != nil {
            rect = layoutManager.extraLineFragmentRect
        } else if storage.length == 0 {
            let height = layoutManager.defaultLineHeight(for: font ?? .monospacedSystemFont(ofSize: 13, weight: .regular))
            rect = NSRect(x: 0, y: 0, width: 0, height: height)
        } else {
            let glyph = layoutManager.glyphIndexForCharacter(at: min(location, storage.length - 1))
            rect = layoutManager.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil)
        }
        let origin = textContainerOrigin
        return NSRect(x: bounds.minX, y: rect.minY + origin.y, width: bounds.width, height: rect.height)
    }

    override func drawBackground(in rect: NSRect) {
        super.drawBackground(in: rect)
        if let statementBand, let band = lineBand(of: statementBand), band.intersects(rect) {
            theme.statementBand.setFill()
            band.intersection(rect).fill(using: .sourceOver)
        }
        if let targetedPart { fill(part: targetedPart, with: theme.targetedPart, in: rect) }
        if let offeredPart, offeredPart != targetedPart { fill(part: offeredPart, with: theme.offeredPart, in: rect) }
        guard highlightsCurrentLine, selectedRange().length == 0, let line = currentLineRect(), line.intersects(rect) else { return }
        theme.currentLine.setFill()
        line.intersection(rect).fill(using: .sourceOver)
    }

    /// The characters of `range` that are laid out in or near the visible part (a statement
    /// can be thousands of lines; only what is seen is asked about).
    private func visiblePart(of range: NSRange) -> NSRange? {
        guard let layoutManager, let container = textContainer, let storage = textStorage, storage.length > 0 else { return nil }
        let origin = textContainerOrigin
        let glyphs = layoutManager.glyphRange(forBoundingRect: visibleRect.offsetBy(dx: -origin.x, dy: -origin.y), in: container)
        let visible = layoutManager.characterRange(forGlyphRange: glyphs, actualGlyphRange: nil)
        let clipped = NSIntersectionRange(NSIntersectionRange(range, NSRange(location: 0, length: storage.length)), visible)
        return clipped.length > 0 ? clipped : nil
    }

    /// From the top of the first visible line of `range` to the bottom of its last, over the
    /// whole width.
    private func lineBand(of range: NSRange) -> NSRect? {
        guard let layoutManager, let part = visiblePart(of: range) else { return nil }
        let first = layoutManager.lineFragmentRect(forGlyphAt: layoutManager.glyphIndexForCharacter(at: part.location), effectiveRange: nil)
        let last = layoutManager.lineFragmentRect(forGlyphAt: layoutManager.glyphIndexForCharacter(at: part.location + part.length - 1), effectiveRange: nil)
        let origin = textContainerOrigin
        return NSRect(x: bounds.minX, y: first.minY + origin.y, width: bounds.width, height: last.maxY - first.minY)
    }

    /// The boxes of the lines of `range`, each as wide as its text, in view coordinates.
    func boxes(of range: NSRange) -> [NSRect] {
        guard let layoutManager, let container = textContainer, let part = visiblePart(of: range) else { return [] }
        let origin = textContainerOrigin
        var boxes: [NSRect] = []
        let glyphs = layoutManager.glyphRange(forCharacterRange: part, actualCharacterRange: nil)
        layoutManager.enumerateLineFragments(forGlyphRange: glyphs) { _, _, _, lineGlyphs, _ in
            let inLine = NSIntersectionRange(lineGlyphs, glyphs)
            guard inLine.length > 0 else { return }
            // Without the line break: its box runs to the edge of the container.
            var characters = layoutManager.characterRange(forGlyphRange: inLine, actualGlyphRange: nil)
            let text: NSString = self.textStorage?.mutableString ?? NSMutableString()
            while characters.length > 0, let scalar = UnicodeScalar(text.character(at: characters.location + characters.length - 1)), CharacterSet.newlines.contains(scalar) {
                characters.length -= 1
            }
            guard characters.length > 0 else { return }
            let box = layoutManager.boundingRect(forGlyphRange: layoutManager.glyphRange(forCharacterRange: characters, actualCharacterRange: nil), in: container)
            boxes.append(box.offsetBy(dx: origin.x, dy: origin.y))
        }
        return boxes
    }

    private func fill(part range: NSRange, with color: NSColor, in dirtyRect: NSRect) {
        let boxes = boxes(of: range)
        guard !boxes.isEmpty else { return }
        // One shape: a box as wide as the widest line, so that a part of many lines reads as
        // a block and not as stripes.
        let left = boxes.map(\.minX).min() ?? 0, right = boxes.map(\.maxX).max() ?? 0
        let block = NSRect(x: left - 3, y: boxes[0].minY, width: right - left + 6, height: boxes[boxes.count - 1].maxY - boxes[0].minY)
        guard block.intersects(dirtyRect) else { return }
        color.setFill()
        NSBezierPath(roundedRect: block, xRadius: 5, yRadius: 5).fill()
    }

    override func setSelectedRanges(_ ranges: [NSValue], affinity: NSSelectionAffinity, stillSelecting: Bool) {
        let before = currentLineRect()
        super.setSelectedRanges(ranges, affinity: affinity, stillSelecting: stillSelecting)
        // The tint of the line moves with the cursor.
        if let before { setNeedsDisplay(before) }
        if let after = currentLineRect() { setNeedsDisplay(after) }
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        drawPlaceholder()
        drawErrorMarks(in: dirtyRect)
    }

    /// One quiet line while there is no text (and nothing is being composed).
    var placeholder: String? { didSet { if placeholder != oldValue { needsDisplay = true } } }
    var showsPlaceholder: Bool { placeholder?.isEmpty == false && (textStorage?.length ?? 0) == 0 && !hasMarkedText() }
    private func drawPlaceholder() {
        guard showsPlaceholder, let placeholder else { return }
        let origin = textContainerOrigin
        let font = self.font ?? .monospacedSystemFont(ofSize: 13, weight: .regular)
        let point = NSPoint(x: origin.x + (textContainer?.lineFragmentPadding ?? 0), y: origin.y)
        (placeholder as NSString).draw(at: point, withAttributes: [.font: font, .foregroundColor: NSColor.tertiaryLabelColor])
    }

    private func drawErrorMarks(in dirtyRect: NSRect) {
        guard !errorMarks.isEmpty, let layoutManager, let container = textContainer, let storage = textStorage else { return }
        let origin = textContainerOrigin
        for mark in errorMarks {
            var range = NSIntersectionRange(mark.range, NSRange(location: 0, length: storage.length))
            // An error at the very end of the text (something is missing): under the last character.
            if range.length == 0 {
                guard storage.length > 0 else { continue }
                range = NSRange(location: max(0, min(mark.range.location, storage.length) - 1), length: 1)
            }
            // Only in the line the mark starts in: a mark over a whole statement of many
            // lines (DuckDB did not say where) would be a page of red.
            let line = storage.mutableString.lineRange(for: NSRange(location: range.location, length: 0))
            range = NSIntersectionRange(range, line)
            // Not under the line break and the blanks before it (their box runs to the edge).
            let whole: NSString = storage.mutableString
            while range.length > 1, let scalar = UnicodeScalar(whole.character(at: range.location + range.length - 1)), CharacterSet.whitespacesAndNewlines.contains(scalar) {
                range.length -= 1
            }
            let glyphs = layoutManager.glyphRange(forCharacterRange: range, actualCharacterRange: nil)
            var underlined = NSRect.zero
            theme.error.setStroke()
            layoutManager.enumerateEnclosingRects(forGlyphRange: glyphs, withinSelectedGlyphRange: NSRange(location: NSNotFound, length: 0), in: container) { rect, _ in
                var box = rect.offsetBy(dx: origin.x, dy: origin.y)
                // A lone line break is "underlined" as one character's width.
                if box.width > 2_000 { box.size.width = 8 }
                guard box.width > 0.5 else { return }
                underlined = box
                guard box.insetBy(dx: -2, dy: -4).intersects(dirtyRect) else { return }
                EditorTextView.squiggle(from: box.minX, to: box.maxX, y: box.maxY - 1.5).stroke()
            }
            drawMessage(mark.message, besideLineOf: range, underlined: underlined)
        }
    }

    /// A wavy line, two points high, that starts and ends on its middle.
    static func squiggle(from start: CGFloat, to end: CGFloat, y: CGFloat) -> NSBezierPath {
        let path = NSBezierPath()
        path.lineWidth = 1.1
        path.lineJoinStyle = .round
        path.move(to: NSPoint(x: start, y: y))
        var x = start
        var up = true
        let step: CGFloat = 2
        while x < end {
            let next = min(x + step, end)
            path.line(to: NSPoint(x: next, y: y + (up ? -1.5 : 1.5) * (next - x) / step))
            if next < end { path.line(to: NSPoint(x: min(next + step, end), y: y)) }
            x = next + step
            up.toggle()
        }
        return path
    }

    /// The first line of the message, small, behind the end of the line the mark is in; cut
    /// short where the visible part of the view ends, left out when there is no room at all.
    private func drawMessage(_ message: String, besideLineOf range: NSRange, underlined: NSRect) {
        guard underlined.height > 0, let place = messagePlace(message, lineOf: range) else { return }
        theme.errorMessageBackground.setFill()
        NSBezierPath(roundedRect: place.box, xRadius: 4, yRadius: 4).fill()
        let height = place.text.size().height
        place.text.draw(with: NSRect(x: place.box.minX + 7, y: place.box.minY + (place.box.height - height) / 2, width: place.box.width - 14, height: height),
                        options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine])
    }

    /// Where an error's words go: beside the line it is in when they fit there whole; else under that line, at the
    /// right, when nothing is written there (the last line, or a short one after it); else beside the line, cut,
    /// when there is room for a few words. `nil`: nowhere (the red line's tool tip has them).
    /// (A statement as wide as the editor had the red line alone, and nothing said.)
    private func messagePlace(_ message: String, lineOf range: NSRange) -> (box: NSRect, text: NSAttributedString, below: Bool)? {
        guard let layoutManager, let storage = textStorage, storage.length > 0, let editorFont = font else { return nil }
        let first = EditorErrorMark.beside(message)
        guard !first.isEmpty else { return nil }
        let glyph = layoutManager.glyphIndexForCharacter(at: min(range.location, storage.length - 1))
        let used = layoutManager.lineFragmentUsedRect(forGlyphAt: glyph, effectiveRange: nil)
        let origin = textContainerOrigin
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineBreakMode = .byTruncatingTail
        let attributes: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: max(10, editorFont.pointSize - 2)), .foregroundColor: theme.error,
                                                         .paragraphStyle: paragraph]
        let text = NSAttributedString(string: first, attributes: attributes)
        let textSize = text.size()
        let height = min(used.height - 2, ceil(textSize.height) + 2)
        let left = used.maxX + origin.x + 18
        let room = visibleRect.maxX - 10 - left
        let wanted = ceil(textSize.width) + 14
        if room < wanted {
            // Under the line: as wide as the words, or as the editor; free when there is no line after it, or one that ends before it.
            let width = min(wanted, visibleRect.width - 20)
            let box = NSRect(x: visibleRect.maxX - 10 - width, y: used.maxY + origin.y + (used.height - height) / 2, width: width, height: height)
            let whole: NSString = storage.mutableString
            let next = NSMaxRange(whole.lineRange(for: NSRange(location: min(range.location, storage.length), length: 0)))
            var isFree = width >= 90
            if isFree, next < storage.length {
                let after = layoutManager.lineFragmentUsedRect(forGlyphAt: layoutManager.glyphIndexForCharacter(at: next), effectiveRange: nil)
                isFree = after.maxX + origin.x + 18 <= box.minX
            }
            if isFree { return (box, text, true) }
        }
        guard room >= 90 else { return nil }
        return (NSRect(x: left, y: used.minY + origin.y + (used.height - height) / 2, width: min(ceil(textSize.width) + 14, room), height: height), text, false)
    }

    /// For checks: where the words of each error are ("beside" its line, "below" it, "nowhere"), and whether they are cut.
    var messagePlacesForChecks: [String] {
        errorMarks.map { mark in
            guard let place = messagePlace(mark.message, lineOf: mark.range) else { return "nowhere" }
            return (place.below ? "below" : "beside") + (place.box.width < ceil(place.text.size().width) + 14 ? ", cut" : "")
        }
    }
}

// MARK: - the gutter

/// Line numbers, and a bar beside the statement that live preview and ⌘↩ apply to. A view
/// beside the scroll view (not an NSRulerView: since macOS 14 a ruler view and its text view
/// draw over each other unless both are told not to), which follows the scrolling.
final class EditorGutterView: NSView, NSViewToolTipOwner {
    weak var textView: EditorTextView?
    var theme = EditorTheme(dark: false) { didSet { needsDisplay = true } }
    var lineIndex = LineIndex() { didSet { needsDisplay = true } }
    /// The statement the bar is drawn beside.
    var statementRange: NSRange? { didSet { if statementRange != oldValue { needsDisplay = true } } }
    /// The part of it that is previewed instead of the whole: a brighter piece of the bar.
    var targetRange: NSRange? { didSet { if targetRange != oldValue { needsDisplay = true } } }

    /// What can be previewed alone, marked beside the line it starts in: a small eye. One per
    /// line; a line where several parts start has one eye and a menu.
    struct Marker: Equatable {
        struct Entry: Equatable {
            var title: String
            /// The spoken and hovered description: "Preview recent".
            var help: String
            var isCurrent: Bool
            var unavailable: String?
            /// The part's place in the text (tinted while the pointer is on its marker).
            var range: NSRange
            /// What the controller needs to choose it.
            var token: Int
        }
        /// The character the line starts with.
        var lineStart: Int
        var entries: [Entry]
    }
    /// A statement that changes the session, beside its first line: a hollow dot while it
    /// has not been run in this tab, a check mark once it has. `isNeeded`: a statement below
    /// is waiting for it.
    struct RunMark: Equatable {
        var lineStart: Int
        var isDone: Bool
        var isNeeded: Bool
    }
    var runMarks: [RunMark] = [] { didSet { if runMarks != oldValue { needsDisplay = true; refreshToolTips() } } }

    private func runMarkRects() -> [(index: Int, rect: NSRect)] {
        guard showsMarkers, !runMarks.isEmpty, let textView, let layoutManager = textView.layoutManager, let length = textView.textStorage?.length, length > 0 else { return [] }
        let visible = textView.visibleRect
        let origin = textView.textContainerOrigin
        var rects: [(Int, NSRect)] = []
        for (index, mark) in runMarks.enumerated() where mark.lineStart < length {
            let line = layoutManager.lineFragmentRect(forGlyphAt: layoutManager.glyphIndexForCharacter(at: mark.lineStart), effectiveRange: nil)
            guard line.maxY + origin.y >= visible.minY, line.minY + origin.y <= visible.maxY else { continue }
            let top = convert(NSPoint(x: 0, y: line.minY + origin.y), from: textView).y
            rects.append((index, NSRect(x: 3, y: top, width: EditorGutterView.markerWidth, height: line.height)))
        }
        return rects
    }

    private func drawRunMarks() {
        for (index, rect) in runMarkRects() {
            let mark = runMarks[index]
            let color = mark.isNeeded ? EditorTheme.color(theme.scheme.prompt) : theme.lineNumber.withAlphaComponent(mark.isDone ? 0.6 : 0.8)
            color.set()
            if mark.isDone {
                // A small check mark.
                let path = NSBezierPath()
                path.lineWidth = 1.3
                path.lineCapStyle = .round
                path.lineJoinStyle = .round
                path.move(to: NSPoint(x: rect.midX - 3.2, y: rect.midY + 0.2))
                path.line(to: NSPoint(x: rect.midX - 0.8, y: rect.midY + 2.6))
                path.line(to: NSPoint(x: rect.midX + 3.4, y: rect.midY - 2.6))
                path.stroke()
            } else {
                let dot = NSBezierPath(ovalIn: NSRect(x: rect.midX - 3, y: rect.midY - 3, width: 6, height: 6))
                dot.lineWidth = mark.isNeeded ? 1.5 : 1.1
                dot.stroke()
            }
        }
    }

    var markers: [Marker] = [] { didSet { if markers != oldValue { needsDisplay = true; refreshToolTips() } } }
    /// Room for the markers is kept whether or not a line has one, so that nothing jumps.
    var showsMarkers = true { didSet { if showsMarkers != oldValue { needsDisplay = true } } }
    /// A marker was clicked (the token of its entry, or of the entry chosen from its menu).
    var onChooseMarker: ((Int) -> Void)?
    /// The pointer is on a marker (the token of its first entry that can be chosen) or left
    /// them (`nil`).
    var onHoverMarker: ((Int?) -> Void)?
    private var hovered: Int?
    private static let markerWidth: CGFloat = 15

    /// Where the marker of each visible line is drawn, in this view.
    private func markerRects() -> [(index: Int, rect: NSRect)] {
        guard showsMarkers, !markers.isEmpty, let textView, let layoutManager = textView.layoutManager, let length = textView.textStorage?.length, length > 0 else { return [] }
        let visible = textView.visibleRect
        let origin = textView.textContainerOrigin
        var rects: [(Int, NSRect)] = []
        for (index, marker) in markers.enumerated() where marker.lineStart < length {
            let line = layoutManager.lineFragmentRect(forGlyphAt: layoutManager.glyphIndexForCharacter(at: marker.lineStart), effectiveRange: nil)
            guard line.maxY + origin.y >= visible.minY, line.minY + origin.y <= visible.maxY else { continue }
            let top = convert(NSPoint(x: 0, y: line.minY + origin.y), from: textView).y
            rects.append((index, NSRect(x: 3, y: top, width: EditorGutterView.markerWidth, height: line.height)))
        }
        return rects
    }

    private func drawMarkers() {
        for (index, rect) in markerRects() {
            let marker = markers[index]
            let current = marker.entries.contains { $0.isCurrent }
            let available = marker.entries.contains { $0.unavailable == nil }
            let color: NSColor = current ? theme.targetBar : (hovered == index && available ? theme.statementBar : theme.lineNumber.withAlphaComponent(available ? 0.75 : 0.35))
            let size = max(8, min(font.pointSize - 3.5, 11))
            let name = current ? "eye.fill" : (marker.entries.count > 1 ? "eye" : "eye")
            guard let symbol = NSImage(systemSymbolName: name, accessibilityDescription: nil)?
                .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: size, weight: current ? .semibold : .regular)) else { continue }
            let image = NSImage(size: symbol.size, flipped: false) { box in
                symbol.draw(in: box)
                color.set()
                box.fill(using: .sourceAtop)
                return true
            }
            let place = NSRect(x: rect.midX - symbol.size.width / 2, y: rect.midY - symbol.size.height / 2, width: symbol.size.width, height: symbol.size.height)
            image.draw(in: place, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
        }
    }

    private func marker(at point: NSPoint) -> Int? {
        markerRects().first { $0.rect.insetBy(dx: -2, dy: 0).contains(point) }?.index
    }

    private func refreshToolTips() {
        removeAllToolTips()
        for (index, rect) in markerRects() { addToolTip(rect, owner: self, userData: UnsafeMutableRawPointer(bitPattern: index + 1)) }
        // (Run marks are told apart from markers by a large offset.)
        for (index, rect) in runMarkRects() { addToolTip(rect, owner: self, userData: UnsafeMutableRawPointer(bitPattern: index + 1_000_001)) }
    }

    func scrolled() {
        needsDisplay = true
        refreshToolTips()
    }

    func view(_ view: NSView, stringForToolTip tag: NSView.ToolTipTag, point: NSPoint, userData data: UnsafeMutableRawPointer?) -> String {
        let index = Int(bitPattern: data) - 1
        if index >= 1_000_000 {
            let mark = index - 1_000_000
            guard runMarks.indices.contains(mark) else { return "" }
            if runMarks[mark].isDone { return "This statement was run in this tab." }
            return runMarks[mark].isNeeded ? "Not run yet, and a statement below needs it. ⌘↩ runs it, ⇧⌘↩ runs all." : "This statement has not been run in this tab. ⌘↩ runs it."
        }
        return markers.indices.contains(index) ? help(markers[index]) : ""
    }

    private func help(_ marker: Marker) -> String {
        if marker.entries.count == 1, let entry = marker.entries.first {
            return entry.unavailable.map { "\(entry.title) cannot be previewed alone: it \($0)." } ?? entry.help + (entry.isCurrent ? " (shown now)" : "")
        }
        return "Preview a part that starts in this line: " + marker.entries.map(\.title).joined(separator: ", ")
    }

    override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        guard let index = marker(at: point) else { return super.mouseDown(with: event) }
        let marker = markers[index]
        if marker.entries.count == 1 {
            guard marker.entries[0].unavailable == nil else { return NSSound.beep() }
            onChooseMarker?(marker.entries[0].token)
            return
        }
        let menu = NSMenu()
        for entry in marker.entries {
            let item = NSMenuItem(title: entry.help, action: #selector(menuChose(_:)), keyEquivalent: "")
            item.target = self
            item.tag = entry.token
            item.state = entry.isCurrent ? .on : .off
            item.isEnabled = entry.unavailable == nil
            if let reason = entry.unavailable { item.toolTip = "It \(reason)." }
            menu.addItem(item)
        }
        menu.autoenablesItems = false
        menu.popUp(positioning: nil, at: NSPoint(x: point.x, y: point.y + 8), in: self)
    }

    @objc private func menuChose(_ item: NSMenuItem) {
        onChooseMarker?(item.tag)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        for area in trackingAreas { removeTrackingArea(area) }
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect], owner: self, userInfo: nil))
    }

    private func pointer(at point: NSPoint?) {
        let index = point.flatMap { marker(at: $0) }
        guard index != hovered else { return }
        hovered = index
        needsDisplay = true
        // The part (the first that can be chosen, of a line with several) is tinted in the text.
        onHoverMarker?(index.flatMap { markers[$0].entries.first { $0.unavailable == nil }?.token })
    }

    /// For pictures: the marker of that line drawn as under the pointer.
    func showHover(lineStart: Int) {
        hovered = markers.firstIndex { $0.lineStart == lineStart }
        needsDisplay = true
    }

    override func mouseMoved(with event: NSEvent) { pointer(at: convert(event.locationInWindow, from: nil)) }
    override func mouseExited(with event: NSEvent) { pointer(at: nil) }

    override func accessibilityChildren() -> [Any]? {
        guard let window else { return [] }
        return markerRects().map { index, rect in
            let frame = window.convertToScreen(convert(rect, to: nil))
            return NSAccessibilityElement.element(withRole: .button, frame: frame, label: help(markers[index]), parent: self)
        }
    }
    override func isAccessibilityElement() -> Bool { false }
    var font = NSFont.monospacedSystemFont(ofSize: 13, weight: .regular) { didSet { needsDisplay = true } }

    override var isFlipped: Bool { true }
    override var isOpaque: Bool { true }

    private var numberFont: NSFont {
        NSFont.monospacedDigitSystemFont(ofSize: max(9, font.pointSize - 2), weight: .regular)
    }

    /// Wide enough for the line numbers of the text (three digits at least), the bar and air.
    var preferredWidth: CGFloat {
        let digits = max(3, String(lineIndex.count).count)
        let digit = ("8" as NSString).size(withAttributes: [.font: numberFont]).width
        return ceil(CGFloat(digits) * digit) + 12 + 10 + (showsMarkers ? EditorGutterView.markerWidth : 0)
    }

    override func draw(_ dirtyRect: NSRect) {
        theme.background.setFill()
        bounds.fill()
        guard let textView, let layoutManager = textView.layoutManager, let container = textView.textContainer else { return }
        let visible = textView.visibleRect
        let origin = textView.textContainerOrigin
        let length = textView.textStorage?.length ?? 0
        // Where a line of the text view is in this view, whatever is between them (a find
        // bar above the text, a scroller below it).
        func y(_ lineRect: NSRect) -> CGFloat { convert(NSPoint(x: 0, y: lineRect.minY + origin.y), from: textView).y }

        let currentLine = lineIndex.line(at: min(textView.selectedRange().location, length))
        let attributes: [NSAttributedString.Key: Any] = [.font: numberFont, .foregroundColor: theme.lineNumber]
        let currentAttributes: [NSAttributedString.Key: Any] = [.font: numberFont, .foregroundColor: theme.currentLineNumber]
        let right = bounds.maxX - 10
        let numberFont = self.numberFont
        // The same for every line (an empty line has no glyph to ask).
        let baseline = layoutManager.defaultBaselineOffset(for: font)
        /// `baseline` is the distance of the text's base line from the top of its line.
        func drawNumber(_ line: Int, in rect: NSRect, baseline: CGFloat) {
            let text = String(line + 1) as NSString
            let attributes = line == currentLine ? currentAttributes : attributes
            let size = text.size(withAttributes: attributes)
            // On the base line of the text beside it.
            text.draw(at: NSPoint(x: right - size.width, y: y(rect) + baseline - numberFont.ascender), withAttributes: attributes)
        }

        var barTop: CGFloat?, barBottom: CGFloat?
        var partTop: CGFloat?, partBottom: CGFloat?
        if length > 0 {
            let glyphs = layoutManager.glyphRange(forBoundingRect: visible.offsetBy(dx: -origin.x, dy: -origin.y), in: container)
            layoutManager.enumerateLineFragments(forGlyphRange: glyphs) { [lineIndex, statementRange, targetRange] rect, _, _, glyphRange, _ in
                let characters = layoutManager.characterRange(forGlyphRange: glyphRange, actualGlyphRange: nil)
                let line = lineIndex.line(at: characters.location)
                if line < lineIndex.count, lineIndex.starts[line] == characters.location {
                    drawNumber(line, in: rect, baseline: baseline)
                }
                if let statement = statementRange, characters.location < statement.location + statement.length,
                   characters.location + characters.length > statement.location {
                    barTop = min(barTop ?? .greatestFiniteMagnitude, y(rect))
                    barBottom = max(barBottom ?? 0, y(rect) + rect.height)
                }
                if let part = targetRange, characters.location < part.location + part.length, characters.location + characters.length > part.location {
                    partTop = min(partTop ?? .greatestFiniteMagnitude, y(rect))
                    partBottom = max(partBottom ?? 0, y(rect) + rect.height)
                }
            }
        }
        // The empty line behind a final line break (or the only line of an empty text).
        if layoutManager.extraLineFragmentTextContainer != nil || length == 0 {
            var rect = layoutManager.extraLineFragmentRect
            if length == 0, rect.height == 0 { rect = NSRect(x: 0, y: 0, width: 0, height: layoutManager.defaultLineHeight(for: font)) }
            if y(rect) < bounds.maxY { drawNumber(lineIndex.count - 1, in: rect, baseline: baseline) }
        }
        if let barTop, let barBottom, barBottom > barTop {
            // With a part targeted the statement's bar steps back and the part's stands out.
            (targetRange == nil ? theme.statementBar : theme.statementBarBehindPart).setFill()
            NSBezierPath(roundedRect: NSRect(x: bounds.maxX - 5, y: barTop + 1, width: 2.5, height: barBottom - barTop - 2), xRadius: 1.25, yRadius: 1.25).fill()
        }
        drawMarkers()
        drawRunMarks()
        if let partTop, let partBottom, partBottom > partTop {
            theme.targetBar.setFill()
            NSBezierPath(roundedRect: NSRect(x: bounds.maxX - 5.5, y: partTop + 1, width: 3.5, height: partBottom - partTop - 2), xRadius: 1.75, yRadius: 1.75).fill()
        }
    }
}
