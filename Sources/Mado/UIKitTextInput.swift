#if os(iOS)
import UIKit

private final class UIKitTextPosition: UITextPosition {
    let offset: Int
    init(_ offset: Int) { self.offset = offset }
}

private final class UIKitTextRange: UITextRange {
    let range: NSRange
    init(_ range: NSRange) { self.range = range }
    override var start: UITextPosition { UIKitTextPosition(range.location) }
    override var end: UITextPosition { UIKitTextPosition(NSMaxRange(range)) }
    override var isEmpty: Bool { range.length == 0 }
}

// UIKit edits a UTF-16 mirror; the application owns the durable document.
extension MadoUIKitView: UITextInput {
    private func bytes(_ range: NSRange, in text: String) -> Range<Int>? {
        guard range.location >= 0, range.length >= 0, range.location <= text.utf16.count,
              range.length <= text.utf16.count - range.location,
              let a = text.imeUTF8Offset(fromUTF16: range.location),
              let b = text.imeUTF8Offset(fromUTF16: NSMaxRange(range)) else { return nil }
        return a..<b
    }

    private func checkedRange(_ value: UITextRange) -> NSRange? {
        guard let range = (value as? UIKitTextRange)?.range, bytes(range, in: imeText) != nil else { return nil }
        return range
    }

    func updateUIKitContext(_ context: IMESurroundingText) {
        let range = NSRange(location: context.utf16Selection.lowerBound, length: context.utf16Selection.count)
        imeHasContext = true
        if let (text, selection) = imeBeforeMark, text == context.text, selection == range { return }
        let hadMark = imeMarkedRange != nil
        let changedText = imeText != context.text
        let changedSelection = imeSelection != range
        if changedText { inputDelegate?.textWillChange(self) }
        if changedSelection { inputDelegate?.selectionWillChange(self) }
        imeText = context.text
        imeSelection = range
        imeBeforeMark = nil
        imeMarkedRange = nil
        if changedText { inputDelegate?.textDidChange(self) }
        if changedSelection { inputDelegate?.selectionDidChange(self) }
        if hadMark { emitEvent?(.ime(.preedit("", cursor: nil))) }
    }

    private func publishPreedit() {
        guard let mark = imeMarkedRange else { return }
        let text = (imeText as NSString).substring(with: mark)
        let range = NSRange(location: imeSelection.location - mark.location, length: imeSelection.length)
        emitEvent?(.ime(.preedit(text, cursor: bytes(range, in: text))))
    }

    func cancelUIKitComposition() {
        guard let (text, selection) = imeBeforeMark else { return }
        imeText = text
        imeSelection = selection
        imeBeforeMark = nil
        imeMarkedRange = nil
        emitEvent?(.ime(.preedit("", cursor: nil)))
    }

    func setMarkedText(_ markedText: String?, selectedRange: NSRange) {
        guard let markedText, !markedText.isEmpty else { cancelUIKitComposition(); return }
        let target = imeMarkedRange ?? imeSelection
        if imeBeforeMark == nil { imeBeforeMark = (imeText, imeSelection) }
        let length = markedText.utf16.count
        let cursor = bytes(selectedRange, in: markedText) == nil ? NSRange(location: length, length: 0) : selectedRange
        imeText = (imeText as NSString).replacingCharacters(in: target, with: markedText)
        imeMarkedRange = NSRange(location: target.location, length: length)
        imeSelection = NSRange(location: target.location + cursor.location, length: cursor.length)
        publishPreedit()
    }

    func unmarkText() {
        guard let mark = imeMarkedRange else { return }
        commitUIKitText((imeText as NSString).substring(with: mark), replacing: mark)
    }

    func commitUIKitText(_ text: String, replacing target: NSRange) {
        let (original, selection) = imeBeforeMark ?? (imeText, imeSelection)
        let range = imeMarkedRange == nil ? target : selection
        guard let replacement = bytes(range, in: original) else { return }
        if imeHasContext {
            imeText = (original as NSString).replacingCharacters(in: range, with: text)
            imeSelection = NSRange(location: range.location + text.utf16.count, length: 0)
        } else {
            imeText = ""
            imeSelection = NSRange(location: 0, length: 0)
        }
        imeMarkedRange = nil
        imeBeforeMark = nil
        if range == selection { emitEvent?(.ime(.commit(text))) }
        else { emitEvent?(.uiKitTextReplacement(range: replacement, text: text)) }
    }

    func deleteUIKitText(compositionOnly: Bool) -> Bool {
        if let mark = imeMarkedRange {
            let composing = (imeText as NSString).substring(with: mark) as NSString
            var selection = NSRange(location: imeSelection.location - mark.location, length: imeSelection.length)
            if selection.length == 0 {
                guard selection.location > 0 else { return true }
                selection = composing.rangeOfComposedCharacterSequence(at: selection.location - 1)
            }
            setMarkedText(composing.replacingCharacters(in: selection, with: ""),
                          selectedRange: NSRange(location: selection.location, length: 0))
            return true
        }
        guard !compositionOnly, imeHasContext else { return false }
        if imeSelection.length > 0 { commitUIKitText("", replacing: imeSelection) }
        else if imeSelection.location > 0 {
            let range = (imeText as NSString).rangeOfComposedCharacterSequence(at: imeSelection.location - 1)
            if let span = bytes(range, in: imeText), let cursor = imeText.imeUTF8Offset(fromUTF16: imeSelection.location) {
                imeText = (imeText as NSString).replacingCharacters(in: range, with: "")
                imeSelection = NSRange(location: range.location, length: 0)
                emitEvent?(.ime(.deleteSurrounding(beforeBytes: cursor - span.lowerBound, afterBytes: span.upperBound - cursor)))
            }
        }
        return true
    }

    var selectedTextRange: UITextRange? {
        get { UIKitTextRange(imeSelection) }
        set {
            guard let newValue, let range = checkedRange(newValue), range != imeSelection else { return }
            if let mark = imeMarkedRange {
                guard range.location >= mark.location, NSMaxRange(range) <= NSMaxRange(mark) else { return }
                imeSelection = range
                publishPreedit()
            } else {
                imeSelection = range
                if let span = bytes(range, in: imeText) { emitEvent?(.uiKitTextSelectionChanged(span)) }
            }
        }
    }
    var markedTextRange: UITextRange? { imeMarkedRange.map(UIKitTextRange.init) }
    var beginningOfDocument: UITextPosition { UIKitTextPosition(0) }
    var endOfDocument: UITextPosition { UIKitTextPosition(imeText.utf16.count) }
    func text(in range: UITextRange) -> String? { checkedRange(range).map { (imeText as NSString).substring(with: $0) } }
    func replace(_ range: UITextRange, withText text: String) {
        guard let range = checkedRange(range) else { return }
        if let mark = imeMarkedRange {
            guard range.location >= mark.location, NSMaxRange(range) <= NSMaxRange(mark) else { return }
            let composing = (imeText as NSString).substring(with: mark) as NSString
            let relative = NSRange(location: range.location - mark.location, length: range.length)
            commitUIKitText(composing.replacingCharacters(in: relative, with: text), replacing: mark)
        } else { commitUIKitText(text, replacing: range) }
    }
    func textRange(from a: UITextPosition, to b: UITextPosition) -> UITextRange? {
        guard let a = (a as? UIKitTextPosition)?.offset, let b = (b as? UIKitTextPosition)?.offset else { return nil }
        let range = NSRange(location: min(a, b), length: abs(a - b))
        return bytes(range, in: imeText) == nil ? nil : UIKitTextRange(range)
    }
    func position(from position: UITextPosition, offset: Int) -> UITextPosition? {
        guard let current = (position as? UIKitTextPosition)?.offset else { return nil }
        let (target, overflow) = current.addingReportingOverflow(offset)
        guard !overflow, target >= 0, target <= imeText.utf16.count else { return nil }
        let boundary = imeText.imeUTF8Offset(fromUTF16: target) != nil ? target : target + (offset < 0 ? -1 : 1)
        return UIKitTextPosition(boundary)
    }
    func position(from position: UITextPosition, in direction: UITextLayoutDirection, offset: Int) -> UITextPosition? {
        guard offset != Int.min else { return nil }
        return self.position(from: position, offset: direction == .left || direction == .up ? -offset : offset)
    }
    func compare(_ position: UITextPosition, to other: UITextPosition) -> ComparisonResult {
        let delta = offset(from: position, to: other)
        return delta > 0 ? .orderedAscending : delta < 0 ? .orderedDescending : .orderedSame
    }
    func offset(from: UITextPosition, to: UITextPosition) -> Int {
        guard let a = from as? UIKitTextPosition, let b = to as? UIKitTextPosition else { return 0 }
        return b.offset - a.offset
    }
    func position(within range: UITextRange, farthestIn direction: UITextLayoutDirection) -> UITextPosition? {
        direction == .left || direction == .up ? range.start : range.end
    }
    func characterRange(byExtending position: UITextPosition, in direction: UITextLayoutDirection) -> UITextRange? {
        guard let end = self.position(from: position, in: direction, offset: 1) else { return nil }
        return textRange(from: position, to: end)
    }
    func baseWritingDirection(for position: UITextPosition, in direction: UITextStorageDirection) -> NSWritingDirection { .natural }
    func setBaseWritingDirection(_ writingDirection: NSWritingDirection, for range: UITextRange) {}
    func firstRect(for range: UITextRange) -> CGRect { imeCaret }
    func caretRect(for position: UITextPosition) -> CGRect { imeCaret }
    func selectionRects(for range: UITextRange) -> [UITextSelectionRect] { [] }
    func closestPosition(to point: CGPoint) -> UITextPosition? { selectedTextRange?.end }
    func closestPosition(to point: CGPoint, within range: UITextRange) -> UITextPosition? {
        guard let range = checkedRange(range) else { return nil }
        return UIKitTextPosition(min(max(imeSelection.location, range.location), NSMaxRange(range)))
    }
    func characterRange(at point: CGPoint) -> UITextRange? { selectedTextRange }
}
#endif
