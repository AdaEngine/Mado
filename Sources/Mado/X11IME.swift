#if os(Linux)
import CX11

final class X11IME {
    private let events: (WindowEvent) -> Void
    private var preedit: [Unicode.Scalar] = []
    private var caret = 0
    var area: (PhysicalPosition, PhysicalSize)?

    init(events: @escaping (WindowEvent) -> Void) { self.events = events }

    func makeContext(_ method: XIM, window: UInt) -> XIC? {
        let context = Unmanaged.passUnretained(self).toOpaque().assumingMemoryBound(to: CChar.self)
        return mado_x11_preedit_context(method, window, context, x11IMEStart, x11IMEDone, x11IMEDraw, x11IMECaret)
    }

    func applyArea(to context: XIC) {
        guard let (position, size) = area else { return }
        mado_x11_ime_area(context, Int16(clamping: position.x), Int16(clamping: position.y),
                         UInt16(clamping: size.width), UInt16(clamping: size.height))
    }

    func clear() {
        if !preedit.isEmpty {
            preedit.removeAll()
            events(.ime(.preedit("", cursor: nil)))
        }
        caret = 0
    }

    func draw(first: Int, length: Int, caret: Int, text: [Unicode.Scalar]?) {
        guard first >= 0, first <= preedit.count, length >= 0, length <= preedit.count - first else { return }
        if let text { preedit.replaceSubrange(first..<(first + length), with: text) }
        self.caret = caret
        publishCaret(visible: caret >= 0)
    }

    func moveCaret(position: Int, direction: XIMCaretDirection, visible: Bool) -> Int32 {
        switch direction {
        case XIMForwardChar: caret += 1
        case XIMBackwardChar: caret -= 1
        case XIMLineStart: caret = 0
        case XIMLineEnd: caret = preedit.count
        case XIMAbsolutePosition: caret = position
        default: break
        }
        caret = min(max(caret, 0), preedit.count)
        publishCaret(visible: visible)
        return Int32(clamping: caret)
    }

    private func publishCaret(visible: Bool) {
        let text = String(String.UnicodeScalarView(preedit))
        let offset = String(String.UnicodeScalarView(preedit.prefix(max(0, caret)))).utf8.count
        events(.ime(.preedit(text, cursor: visible && !text.isEmpty ? offset..<offset : nil)))
    }
}

private func withX11IME(_ client: XPointer?, _ action: (X11IME) -> Void) {
    guard let client else { return }
    let ime = Unmanaged<X11IME>.fromOpaque(UnsafeMutableRawPointer(client)).takeUnretainedValue()
    action(ime)
}

private let x11IMEStart: mado_xim_start = { _, client, _ in
    withX11IME(client) { $0.clear() }
    return -1
}

private let x11IMEDone: XIMProc = { _, client, _ in withX11IME(client) { $0.clear() } }

private let x11IMEDraw: XIMProc = { _, client, data in
    guard let data else { return }
    let draw = UnsafeRawPointer(data).assumingMemoryBound(to: XIMPreeditDrawCallbackStruct.self).pointee
    let text: [Unicode.Scalar]?
    if let value = draw.text?.pointee {
        if value.encoding_is_wchar != 0, let chars = value.string.wide_char {
            // Glibc's wchar_t is signed on some Linux targets and unsigned on others.
            text = UnsafeBufferPointer(start: chars, count: Int(value.length)).map {
                Unicode.Scalar(UInt32(truncatingIfNeeded: $0)) ?? "\u{fffd}"
            }
        } else if value.encoding_is_wchar == 0, let chars = value.string.multi_byte {
            text = Array(String(cString: chars).unicodeScalars)
        } else {
            // A feedback-only update leaves the current text intact.
            text = nil
        }
    } else {
        text = []
    }
    let first = Int(draw.chg_first), length = Int(draw.chg_length), caret = Int(draw.caret)
    withX11IME(client) { $0.draw(first: first, length: length, caret: caret, text: text) }
}

private let x11IMECaret: XIMProc = { _, client, data in
    guard let client, let data else { return }
    let request = UnsafeMutableRawPointer(data).assumingMemoryBound(to: XIMPreeditCaretCallbackStruct.self)
    let position = Int(request.pointee.position)
    let direction = request.pointee.direction
    let visible = request.pointee.style != XIMIsInvisible
    let ime = Unmanaged<X11IME>.fromOpaque(UnsafeMutableRawPointer(client)).takeUnretainedValue()
    request.pointee.position = ime.moveCaret(position: position, direction: direction, visible: visible)
}
#endif
