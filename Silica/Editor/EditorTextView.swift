import AppKit

/// The editor's text view: an NSTextView that also draws indent guides and,
/// when turned on, marks for invisible characters.
///
/// Guides are thin vertical lines at each indentation level, drawn behind the text
/// (TextKit 2 renders text in layers above the view's own drawing). A line indented
/// by N columns gets a guide at columns 0, unit, 2·unit… below N, so the lines inside
/// a block show a guide at the column of the line that opened it. Blank lines borrow
/// their indent from the nearest non-blank lines, as VS Code does (see `blankLineIndent`),
/// so guides run through blank lines inside a block, including right after its opening
/// line, but stop where the block ends.
final class EditorTextView: NSTextView {
    /// Columns a tab advances (a setting); the paragraph style sets tab stops to match.
    static var tabWidth: Int { EditorSettings.shared.tabWidth }

    var showsIndentGuides = EditorSettings.shared.showsIndentGuides {
        didSet { needsDisplay = true }
    }

    var showsInvisibles = EditorSettings.shared.showsInvisibles {
        didSet { if showsInvisibles != oldValue { needsDisplay = true } }
    }

    /// How the file indents, detected from the text when it opens or reloads.
    struct Indentation: Equatable {
        var usesTabs: Bool
        /// Columns per level: 2, 4 or 8, or the tab width for tabs.
        var width: Int

        /// The text one level of indentation inserts.
        var unitString: String { usesTabs ? "\t" : String(repeating: " ", count: width) }
    }

    /// The language being edited, for comment markers and block-opening `:`.
    var language: SyntaxLanguage?
    /// Inserted by Return; matches the file (`\n` or `\r\n`).
    var lineEnding = "\n"

    private var cachedIndentation: Indentation?

    private struct CachedInvisibles {
        let font: NSFont
        let isDark: Bool
        let space: CTLine
        let tab: CTLine
        let lineEnd: CTLine
    }
    private var cachedInvisibles: CachedInvisibles?

    /// The extra carets (see EditorTextView+Carets.swift).
    let caretState = CaretState()

    deinit {
        for observer in caretState.focusObservers {
            NotificationCenter.default.removeObserver(observer)
        }
    }

    var indentation: Indentation {
        if let cachedIndentation { return cachedIndentation }
        let detected = Self.detectIndentation(in: (textStorage?.string ?? "") as NSString)
        cachedIndentation = detected
        return detected
    }

    /// Detects the indentation again; it's otherwise kept from when the file opened,
    /// as in VS Code, so editing doesn't flip it.
    func redetectIndentation() {
        cachedIndentation = nil
    }

    /// Whether a point in the window is under something that floats over the text
    /// (the status bar). It isn't an AppKit view, so the text view still gets the
    /// pointer's moves there, and would show its I-beam over the bar's buttons.
    var isCovered: ((NSPoint) -> Bool)?

    override func mouseMoved(with event: NSEvent) {
        if isCovered?(event.locationInWindow) == true {
            NSCursor.arrow.set()
        } else {
            super.mouseMoved(with: event)
        }
    }

    override func cursorUpdate(with event: NSEvent) {
        if isCovered?(event.locationInWindow) == true {
            NSCursor.arrow.set()
        } else {
            super.cursorUpdate(with: event)
        }
    }

    override func mouseDown(with event: NSEvent) {
        if GitInlineDiffZoneController.shared.isVisible {
            GitInlineDiffZoneController.shared.close()
        }
        super.mouseDown(with: event)
    }

    override func didChangeText() {
        super.didChangeText()
        if GitInlineDiffZoneController.shared.isVisible {
            GitInlineDiffZoneController.shared.close()
        }
        caretsDidSeeTextChange()
        // Guides follow the text, so any edit can move them.
        setNeedsDisplay(visibleRect)
    }

    override func cancelOperation(_ sender: Any?) {
        if GitInlineDiffZoneController.shared.isVisible {
            GitInlineDiffZoneController.shared.close()
            return
        }
        if hasExtraCarets {
            removeExtraCarets()
            return
        }
        super.cancelOperation(sender)
    }

    // Extra carets move with the text's layout, and show only while the editor has focus.

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        if hasExtraCarets { updateCaretIndicators() }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        observeFocusForCarets()
    }

    // The window still has the old first responder while these run, so they say which
    // way the focus went.

    override func becomeFirstResponder() -> Bool {
        let became = super.becomeFirstResponder()
        if became, hasExtraCarets { updateCaretIndicators(isFirstResponder: true) }
        return became
    }

    override func resignFirstResponder() -> Bool {
        let resigned = super.resignFirstResponder()
        if resigned, hasExtraCarets { updateCaretIndicators(isFirstResponder: false) }
        return resigned
    }

    /// TextKit 2 can move its viewport toward `range` without scrolling the view when
    /// the range is already on screen, and nothing lays the viewport out again. The
    /// text view then reports no visible text, so the find bar counts matches but
    /// highlights none. Laying the viewport out puts it back where the view is.
    override func scrollRangeToVisible(_ range: NSRange) {
        super.scrollRangeToVisible(range)
        textLayoutManager?.textViewportLayoutController.layoutViewport()
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        drawExtraSelections(in: dirtyRect)
        if showsIndentGuides {
            drawIndentGuides(in: dirtyRect)
        }
        if showsInvisibles {
            drawInvisibles(in: dirtyRect)
        }
    }

    // MARK: Gutter mask

    private var gutterMask: CALayer?

    /// Hides everything left of `minX` (in this view's coordinates): the part of the
    /// text under the line-number gutter when scrolled sideways.
    func maskOutGutter(startingAt minX: CGFloat) {
        guard let layer else { return }
        guard minX > 0 else {
            if layer.mask != nil { layer.mask = nil }
            return
        }
        let mask = gutterMask ?? {
            let mask = CALayer()
            mask.backgroundColor = NSColor.black.cgColor
            gutterMask = mask
            return mask
        }()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        mask.frame = CGRect(x: minX, y: 0, width: max(0, bounds.width - minX), height: bounds.height)
        CATransaction.commit()
        if layer.mask !== mask { layer.mask = mask }
    }

    // MARK: Drawing

    private func drawIndentGuides(in dirtyRect: NSRect) {
        guard let layoutManager = textLayoutManager,
              let contentManager = layoutManager.textContentManager,
              let storage = textStorage, storage.length > 0,
              let font else { return }

        let text = storage.string as NSString
        let unit = indentation.width
        let charWidth = (" " as NSString).size(withAttributes: [.font: font]).width
        let origin = textContainerOrigin
        let baseX = origin.x + (textContainer?.lineFragmentPadding ?? 0)
        let scale = window?.backingScaleFactor ?? 2
        let documentStart = layoutManager.documentRange.location
        let top = CGPoint(x: 0, y: max(0, dirtyRect.minY - origin.y))
        let start = layoutManager.textLayoutFragment(for: top)?.rangeInElement.location ?? documentStart

        SyntaxTheme.indentGuide.setFill()
        var previousIndent: Int?

        layoutManager.enumerateTextLayoutFragments(from: start, options: [.ensuresLayout]) { fragment in
            let frame = fragment.layoutFragmentFrame
            guard frame.minY + origin.y <= dirtyRect.maxY else { return false }

            let offset = contentManager.offset(from: documentStart, to: fragment.rangeInElement.location)
            let indent: Int
            if let own = Self.indent(ofLineAt: offset, in: text) {
                indent = own
                previousIndent = own
            } else {
                indent = Self.blankLineIndent(
                    above: previousIndent ?? Self.indentOfNonBlankLine(before: offset, in: text),
                    below: Self.indentOfNonBlankLine(after: offset, in: text),
                    unit: unit
                )
            }

            let guides = (indent + unit - 1) / unit
            for level in 0..<guides {
                let x = (baseX + CGFloat(level * unit) * charWidth) * scale
                NSRect(x: x.rounded() / scale, y: origin.y + frame.minY, width: 1, height: frame.height).fill()
            }
            return true
        }
    }

    /// Draws a faint mark where each space (·), tab (→) and line end (¬) is.
    /// Like the guides, the marks are drawn behind the text: whitespace has no
    /// glyph of its own, so nothing covers them.
    private func drawInvisibles(in dirtyRect: NSRect) {
        guard let layoutManager = textLayoutManager,
              let storage = textStorage, storage.length > 0,
              let font else { return }

        guard let context = NSGraphicsContext.current?.cgContext else { return }

        let origin = textContainerOrigin
        let isDark = effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
        let marks: CachedInvisibles
        if let cached = cachedInvisibles, cached.font == font, cached.isDark == isDark {
            marks = cached
        } else {
            let attributes: [NSAttributedString.Key: Any] = [
                .font: font,
                NSAttributedString.Key(kCTForegroundColorAttributeName as String): SyntaxTheme.invisible.cgColor,
            ]
            func mark(_ string: String) -> CTLine {
                CTLineCreateWithAttributedString(NSAttributedString(string: string, attributes: attributes))
            }
            let created = CachedInvisibles(
                font: font,
                isDark: isDark,
                space: mark("\u{00B7}"),
                tab: mark("\u{2192}"),
                lineEnd: mark("\u{00AC}")
            )
            cachedInvisibles = created
            marks = created
        }
        let space = marks.space
        let tab = marks.tab
        let lineEnd = marks.lineEnd
        // Core Text draws upward from the baseline; the view is flipped.
        let textMatrix = context.textMatrix
        context.textMatrix = CGAffineTransform(scaleX: 1, y: -1)
        defer { context.textMatrix = textMatrix }
        let top = CGPoint(x: 0, y: max(0, dirtyRect.minY - origin.y))
        let start = layoutManager.textLayoutFragment(for: top)?.rangeInElement.location
            ?? layoutManager.documentRange.location

        layoutManager.enumerateTextLayoutFragments(from: start, options: [.ensuresLayout]) { fragment in
            let frame = fragment.layoutFragmentFrame
            guard frame.minY + origin.y <= dirtyRect.maxY else { return false }

            for line in fragment.textLineFragments {
                let text = line.attributedString.string as NSString
                let range = line.characterRange
                let bounds = line.typographicBounds
                let lineOrigin = CGPoint(x: origin.x + frame.minX + bounds.minX, y: origin.y + frame.minY + bounds.minY)
                guard lineOrigin.y <= dirtyRect.maxY, lineOrigin.y + bounds.height >= dirtyRect.minY else { continue }
                let baseline = lineOrigin.y + line.glyphOrigin.y

                // Only the stretch of a long row that's being drawn: start at the
                // character at the left edge and stop past the right one.
                var first = range.location
                let left = dirtyRect.minX - lineOrigin.x
                if left > 0 {
                    let probe = CGPoint(x: left, y: bounds.height / 2)
                    first = max(range.location, line.characterIndex(for: probe) - 1)
                }
                for index in first..<NSMaxRange(range) {
                    let mark: CTLine
                    switch text.character(at: index) {
                    case 0x20: mark = space
                    case 0x09: mark = tab
                    case 0x0D, 0x2028, 0x2029: mark = lineEnd
                    // `\r\n` is one line end, marked at its `\r`.
                    case 0x0A where index == 0 || text.character(at: index - 1) != 0x0D: mark = lineEnd
                    default: continue
                    }
                    let x = lineOrigin.x + line.locationForCharacter(at: index).x
                    if x > dirtyRect.maxX { break }
                    context.textPosition = CGPoint(x: x, y: baseline)
                    CTLineDraw(mark, context)
                }
            }
            return true
        }
    }

    // MARK: Indentation

    /// One level deeper than the shallower neighbor, but no deeper than the deeper one:
    /// a blank line after `{` joins the block it opens, one between two lines of a block
    /// keeps its depth, and one after `}` before less-indented code drops out.
    private static func blankLineIndent(above: Int?, below: Int?, unit: Int) -> Int {
        guard let above, let below else { return 0 }
        if above == below { return below }
        return min(min(above, below) + unit, max(above, below))
    }

    /// Indent of the line starting at `offset` in columns, or `nil` for a blank line.
    private static func indent(ofLineAt offset: Int, in text: NSString) -> Int? {
        var column = 0
        var index = offset
        while index < text.length {
            switch text.character(at: index) {
            case 0x20: column += 1
            case 0x09: column += tabWidth - column % tabWidth
            case 0x0A, 0x0D: return nil
            default: return column
            }
            index += 1
        }
        return nil
    }

    /// Indent of the nearest non-blank line above the line starting at `offset`.
    private static func indentOfNonBlankLine(before offset: Int, in text: NSString) -> Int? {
        var lineStart = offset
        for _ in 0..<1000 {
            guard lineStart > 0 else { return nil }
            lineStart = text.lineRange(for: NSRange(location: lineStart - 1, length: 0)).location
            if let indent = indent(ofLineAt: lineStart, in: text) { return indent }
        }
        return nil
    }

    /// Indent of the nearest non-blank line below the line starting at `offset`.
    private static func indentOfNonBlankLine(after offset: Int, in text: NSString) -> Int? {
        var lineStart = NSMaxRange(text.lineRange(for: NSRange(location: offset, length: 0)))
        for _ in 0..<1000 {
            guard lineStart < text.length else { return nil }
            if let indent = indent(ofLineAt: lineStart, in: text) { return indent }
            lineStart = NSMaxRange(text.lineRange(for: NSRange(location: lineStart, length: 0)))
        }
        return nil
    }

    /// Picks the indentation from the first lines: tabs if most indented lines start
    /// with a tab, otherwise spaces with the most common step between lines (2, 4 or 8).
    private static func detectIndentation(in text: NSString) -> Indentation {
        var tabLines = 0
        var spaceLines = 0
        var steps: [Int: Int] = [:]
        var previous = 0
        var lineStart = 0
        var lines = 0
        while lineStart < text.length, lines < 2000 {
            let first = text.character(at: lineStart)
            if let indent = Self.indent(ofLineAt: lineStart, in: text) {
                if first == 0x09 { tabLines += 1 } else if first == 0x20 { spaceLines += 1 }
                let step = indent - previous
                if step > 1, step <= 8 { steps[step, default: 0] += 1 }
                previous = indent
            }
            lineStart = NSMaxRange(text.lineRange(for: NSRange(location: lineStart, length: 0)))
            lines += 1
        }
        let settings = EditorSettings.shared
        // Nothing indented yet (a new file): the style from Settings.
        if tabLines == 0 && spaceLines == 0 {
            return Indentation(usesTabs: settings.indentsWithTabs, width: settings.tabWidth)
        }
        if tabLines > spaceLines {
            return Indentation(usesTabs: true, width: tabWidth)
        }
        let width = [2, 4, 8].max { steps[$0, default: 0] < steps[$1, default: 0] }
            .flatMap { steps[$0, default: 0] > 0 ? $0 : nil } ?? settings.tabWidth
        return Indentation(usesTabs: false, width: width)
    }
}
