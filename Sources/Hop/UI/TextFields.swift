import AppKit
import SwiftUI

/// A one-line text field that takes the keyboard as soon as it appears.
///
/// SwiftUI's own field takes focus a moment after it's shown, if at all, so
/// keys typed straight after ⌘T could land in the page. This asks the window
/// for the keyboard directly when the field goes on screen.
struct FocusField: NSViewRepresentable {
    /// Names the field for the debug driver.
    var name: String
    var text: String
    var placeholder: String
    var fontSize: CGFloat
    var weight: NSFont.Weight = .regular
    /// A click anywhere else finishes the edit, as renaming in Finder does.
    var endsOnClickElsewhere = false
    /// Whether the field takes keyboard focus automatically when added to a window.
    var autoFocus = true
    /// Whether `text` shows when it changes during an edit too. It has to be
    /// kept up with what's typed, then, or each key would be undone.
    var showsTextWhileEditing = false
    /// Raise it to give the field the keyboard again while it's on screen.
    var focusRequests = 0
    /// Offered as the user types: a longer text that starts with what was
    /// typed. Shown with the added part selected, as browsers complete addresses.
    var complete: ((String) -> String?)?
    /// What's typed, and the completed text if one is showing.
    var onChange: (_ typed: String, _ completed: String?) -> Void = { _, _ in }
    /// Keys the field would otherwise handle itself (arrows, Return, Escape).
    /// Return true to take the key.
    var onCommand: (Selector) -> Bool = { _ in false }
    /// Up and down (-1 and 1) choose from a list below: what the field shows
    /// for the choice, there to edit, or nil for what was typed. With this
    /// set, Tab never moves the keyboard elsewhere.
    var onMove: ((_ step: Int) -> String?)?
    /// The field lost the keyboard.
    var onEnd: () -> Void = {}

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> FocusTextField {
        let field = FocusTextField()
        field.endsOnClickElsewhere = endsOnClickElsewhere
        field.autoFocus = autoFocus
        field.identifier = NSUserInterfaceItemIdentifier(name)
        field.stringValue = text
        field.placeholderString = placeholder
        field.font = .systemFont(ofSize: fontSize, weight: weight)
        field.isBordered = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.lineBreakMode = .byTruncatingTail
        field.cell?.isScrollable = true
        field.cell?.wraps = false
        field.cell?.usesSingleLineMode = true
        field.delegate = context.coordinator
        field.isAutomaticTextCompletionEnabled = false
        let coordinator = context.coordinator
        field.clickedInside = { [weak field, weak coordinator] in
            guard let field, let editor = field.currentEditor() as? NSTextView else { return }
            coordinator?.accept(editor.string)
        }
        field.setContentHuggingPriority(.defaultLow, for: .horizontal)
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return field
    }

    func updateNSView(_ field: FocusTextField, context: Context) {
        let focusAsked = context.coordinator.parent.focusRequests != focusRequests
        context.coordinator.parent = self
        // Text set from outside (not typed) shows up, without fighting the typist.
        if let editor = field.currentEditor() as? NSTextView {
            if showsTextWhileEditing { context.coordinator.replaceText(with: text, in: editor) }
        } else if field.stringValue != text {
            field.stringValue = text
        }
        // After this update: the field losing the keyboard may change state of its own.
        if focusAsked { DispatchQueue.main.async { [weak field] in field?.focusAgain() } }
    }

    final class Coordinator: NSObject, NSTextFieldDelegate {
        var parent: FocusField
        private var deleting = false
        /// A completion on show: what was typed, and the whole text with the
        /// added part selected after it.
        private var showing: (typed: String, shown: String)?
        /// What the field had before a choice's text took its place, to put back.
        private var before: (text: String, selection: NSRange, showing: (typed: String, shown: String)?)?
        /// The field's text is changing to a choice's (or back), not by typing.
        private var previewing = false

        init(_ parent: FocusField) { self.parent = parent }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
            let name = NSStringFromSelector(selector)
            deleting = name.hasPrefix("delete")
            if let onMove = parent.onMove,
               let step = [#selector(NSResponder.moveUp(_:)): -1, #selector(NSResponder.moveDown(_:)): 1][selector] {
                preview(onMove(step), in: textView)
                return true
            }
            if parent.onCommand(selector) { return true }
            // Moving right or to the end takes the completion as typed.
            if [#selector(NSResponder.moveRight(_:)), #selector(NSResponder.moveToEndOfLine(_:)),
                #selector(NSResponder.moveToEndOfDocument(_:)), #selector(NSResponder.insertTab(_:))].contains(selector),
               textView.selectedRange().length > 0, NSMaxRange(textView.selectedRange()) == (textView.string as NSString).length {
                textView.setSelectedRange(NSRange(location: (textView.string as NSString).length, length: 0))
                accept(textView.string)
                return true
            }
            // Any other move keeps the text as it shows.
            if name.hasPrefix("move") { accept(textView.string) }
            return selector == #selector(NSResponder.insertTab(_:)) && parent.onMove != nil
        }

        /// Shows a choice's text with the caret at its end, or puts back what
        /// was there before. Nothing counts as typed until it's edited.
        private func preview(_ text: String?, in editor: NSTextView) {
            guard text != nil || before != nil else { return }
            let old = before ?? (editor.string, editor.selectedRange(), showing)
            let new = text ?? old.text
            replaceText(with: new, in: editor)
            editor.setSelectedRange(text == nil ? old.selection : NSRange(location: (new as NSString).length, length: 0))
            showing = text == nil ? old.showing : nil
            before = text == nil ? nil : old
        }

        /// Shows other text without it counting as typed. Through the editor,
        /// so ⌘Z still has the right text to work on.
        func replaceText(with text: String, in editor: NSTextView) {
            guard text != editor.string else { return }
            previewing = true
            editor.breakUndoCoalescing()
            editor.insertText(text, replacementRange: NSRange(location: 0, length: (editor.string as NSString).length))
            editor.breakUndoCoalescing()
            previewing = false
        }

        /// The completion becomes what's typed, as when you click in it. It
        /// still counts as that completion, so it goes where it would have.
        func accept(_ text: String) {
            guard let accepted = showing else { return }
            showing = nil
            parent.onChange(text, text == accepted.shown ? text : nil)
        }

        func controlTextDidBeginEditing(_ notification: Notification) {
            ((notification.object as? NSTextField)?.currentEditor() as? NSTextView)?.quietForAddresses()
        }

        func controlTextDidChange(_ notification: Notification) {
            guard let field = notification.object as? NSTextField,
                  let editor = field.currentEditor() as? NSTextView, !previewing else { return }
            before = nil
            var typed = editor.string
            defer { deleting = false }
            let caret = editor.selectedRange()
            var atEnd = caret.length == 0 && caret.location == (typed as NSString).length
            // A key typed while a completion showed replaces its added part. If
            // that part somehow lost its selection (the system's own typing
            // aids can do that), the key landed after it instead: put it right.
            // Only when the edit was an insertion right after the whole
            // completion; a paste over a selection (⌘A, then ⌘V) isn't one.
            let edit = (field as? FocusTextField)?.lastEdit
            // ⌘Z puts back text of its own, and its next step counts on it staying as it is.
            let undoing = editor.undoManager.map { $0.isUndoing || $0.isRedoing } ?? false
            if let showing, let edit, !deleting, !undoing, atEnd, !editor.hasMarkedText(),
               edit.range.length == 0, edit.range.location == (showing.shown as NSString).length,
               typed.count > showing.shown.count, typed.hasPrefix(showing.shown) {
                typed = showing.typed + typed.dropFirst(showing.shown.count)
                editor.string = typed
                atEnd = true
            }
            showing = nil
            guard let complete = parent.complete, !deleting, !undoing, atEnd, !editor.hasMarkedText(),
                  let completed = complete(typed),
                  completed.count > typed.count,
                  completed.lowercased().hasPrefix(typed.lowercased())
            else {
                parent.onChange(typed, nil)
                return
            }
            // Keep what was typed as typed; add the rest, selected, so the next key replaces it.
            let rest = String(completed.dropFirst(typed.count))
            let shown = typed + rest
            editor.string = shown
            editor.setSelectedRange(NSRange(location: (typed as NSString).length, length: (rest as NSString).length))
            showing = (typed, shown)
            parent.onChange(typed, shown)
        }

        func controlTextDidEndEditing(_ notification: Notification) {
            showing = nil
            before = nil
            parent.onEnd()
        }
    }
}

extension NSTextView {
    /// No autocorrect, predictions, completions or smart quotes: an address
    /// or a search is typed exactly as meant, and the system's suggestions
    /// would fight Hop's own completion.
    func quietForAddresses() {
        isAutomaticSpellingCorrectionEnabled = false
        isContinuousSpellCheckingEnabled = false
        isGrammarCheckingEnabled = false
        isAutomaticTextCompletionEnabled = false
        isAutomaticTextReplacementEnabled = false
        isAutomaticQuoteSubstitutionEnabled = false
        isAutomaticDashSubstitutionEnabled = false
        isAutomaticDataDetectionEnabled = false
        isAutomaticLinkDetectionEnabled = false
        inlinePredictionType = .no
    }
}

final class FocusTextField: NSTextField {
    var endsOnClickElsewhere = false
    var autoFocus = true
    /// The last edit typed into the field: what it replaced, and with what.
    var lastEdit: (range: NSRange, text: String)?

    // NSTextField answers this for its editor, but Swift doesn't see it, so
    // it's taken over by name and passed on to NSTextField's own.
    @objc(textView:shouldChangeTextInRange:replacementString:)
    func recordEdit(_ textView: NSTextView, shouldChangeTextIn range: NSRange, replacementString: String?) -> Bool {
        lastEdit = (range, replacementString ?? "")
        let selector = NSSelectorFromString("textView:shouldChangeTextInRange:replacementString:")
        guard let original = class_getMethodImplementation(NSTextField.self, selector) else { return true }
        typealias Original = @convention(c) (AnyObject, Selector, NSTextView, NSRange, NSString?) -> Bool
        return unsafeBitCast(original, to: Original.self)(self, selector, textView, range, replacementString as NSString?)
    }

    /// A click inside while editing.
    var clickedInside: () -> Void = {}
    private var clickWatch: Any?

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if let clickWatch {
            NSEvent.removeMonitor(clickWatch)
            self.clickWatch = nil
        }
        guard window != nil else { return }
        if autoFocus {
            takeKeyboard()
            // SwiftUI may still be settling the view in; ask again once it has.
            DispatchQueue.main.async { [weak self] in self?.takeKeyboard() }
        }
        watchClicks()
    }

    /// Most of the window doesn't take the keyboard when clicked, so without
    /// this a click on a sidebar row would leave a rename still editing.
    private func watchClicks() {
        clickWatch = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] event in
            guard let self, let window = self.window, event.window === window, self.currentEditor() != nil else { return event }
            let point = self.convert(event.locationInWindow, from: nil)
            if self.bounds.contains(point) {
                self.clickedInside()
            } else if self.endsOnClickElsewhere {
                window.makeFirstResponder(nil)
            }
            return event
        }
    }

    /// Takes the keyboard back if it went elsewhere, with the text selected to type over.
    func focusAgain() {
        takeKeyboard()
        guard let editor = currentEditor() else { return }
        editor.selectAll(nil)
        // Already had the keyboard: nothing has told the buffer yet.
        if let name = identifier?.rawValue { KeyBuffer.arrived(name) }
    }

    private func takeKeyboard() {
        guard let window, currentEditor() == nil else { return }
        if window.makeFirstResponder(self) {
            (currentEditor() as? NSTextView)?.quietForAddresses()
            if let name = identifier?.rawValue { KeyBuffer.arrived(name) }
        }
    }
}

/// Keys typed between asking for a text field and its arrival on screen.
///
/// ⌘T then typing straight away is normal, but the field takes a moment to
/// appear; until then keys would land in the page. They're held here and
/// handed to the field, in order, once it has the keyboard.
enum KeyBuffer {
    private static var waitingFor: String?
    private static var held: [NSEvent] = []
    private static var monitor: Any?
    private static var deadline: Task<Void, Never>?

    /// Starts holding keys for the field named `name`.
    static func hold(for name: String) {
        release()
        waitingFor = name
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            MainActor.assumeIsolated {
                held.append(event)
            }
            return nil
        }
        // If the field never shows up, the keys go where they would have.
        deadline = Task {
            try? await Task.sleep(for: .milliseconds(800))
            if !Task.isCancelled { release() }
        }
    }

    /// The field has the keyboard: it gets what was typed. Keys keep being
    /// held a moment longer: a field that has only just taken the keyboard
    /// can take a key late, and the next one would overtake it.
    static func arrived(_ name: String) {
        guard waitingFor == name else { return }
        waitingFor = nil
        deadline?.cancel()
        deadline = Task {
            try? await Task.sleep(for: .milliseconds(60))
            if !Task.isCancelled { release() }
        }
    }

    private static func release() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        waitingFor = nil
        deadline?.cancel()
        deadline = nil
        let events = held
        held = []
        // Back to the front of the queue, in order, ahead of anything typed
        // since: the text system takes keys one turn of the event loop at a
        // time, and handed several at once it drops or reorders them.
        for event in events.reversed() { NSApp.postEvent(event, atStart: true) }
    }
}
