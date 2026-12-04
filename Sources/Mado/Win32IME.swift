#if os(Windows)
import WinSDK

final class Win32IME {
    private let events: (WindowEvent) -> Void
    private var cursorArea: RECT?
    private var hasPreedit = false
    private var isComposing = false
    private(set) var isEnabled = false

    init(events: @escaping (WindowEvent) -> Void) { self.events = events }

    func setEnabled(_ enabled: Bool, on window: HWND) throws {
        guard enabled != isEnabled else { return }
        guard ImmAssociateContextEx(window, nil, enabled ? DWORD(IACE_DEFAULT) : 0) else {
            throw win32Error("ImmAssociateContextEx")
        }
        isEnabled = enabled
        if enabled {
            applyCursorArea(on: window)
            events(.ime(.enabled))
        } else {
            cancelComposition()
            events(.ime(.disabled))
        }
    }

    func startComposition(on window: HWND) {
        isComposing = true
        applyCursorArea(on: window)
    }

    func setCursorArea(position: PhysicalPosition, size: PhysicalSize, on window: HWND) {
        cursorArea = RECT(left: position.x, top: position.y,
                          right: LONG(clamping: Int64(position.x) + Int64(size.width)),
                          bottom: LONG(clamping: Int64(position.y) + Int64(size.height)))
        applyCursorArea(on: window)
    }

    func applyCursorArea(on window: HWND) {
        guard isEnabled, let cursorArea, let context = ImmGetContext(window) else { return }
        defer { ImmReleaseContext(window, context) }
        let point = POINT(x: cursorArea.left, y: cursorArea.bottom)
        var composition = COMPOSITIONFORM(dwStyle: DWORD(CFS_POINT), ptCurrentPos: point, rcArea: cursorArea)
        ImmSetCompositionWindow(context, &composition)
        var candidates = CANDIDATEFORM(dwIndex: 0, dwStyle: DWORD(CFS_EXCLUDE), ptCurrentPos: point, rcArea: cursorArea)
        ImmSetCandidateWindow(context, &candidates)
    }

    func compositionChanged(on window: HWND, flags: DWORD) {
        guard isEnabled && isComposing else { return }
        if flags == 0 { clearPreedit(); return }
        guard let context = ImmGetContext(window) else { return }
        defer { ImmReleaseContext(window, context) }

        if flags & DWORD(GCS_RESULTSTR) != 0, let text = compositionString(context, kind: DWORD(GCS_RESULTSTR)) {
            hasPreedit = false
            if !text.isEmpty { events(.ime(.commit(text))) }
        }
        if flags & DWORD(GCS_COMPSTR | GCS_CURSORPOS) != 0,
           let text = compositionString(context, kind: DWORD(GCS_COMPSTR)) {
            let position = ImmGetCompositionStringW(context, DWORD(GCS_CURSORPOS), nil, 0)
            let cursor = position < 0 ? nil : utf8Cursor(in: text, at: Int(position))
            hasPreedit = !text.isEmpty
            events(.ime(.preedit(text, cursor: cursor)))
        }
    }

    func endComposition(on window: HWND) {
        isComposing = false
        guard isEnabled && hasPreedit else { return }
        // Some IMEs finish before delivering a separate result message.
        if let context = ImmGetContext(window) {
            defer { ImmReleaseContext(window, context) }
            if let text = compositionString(context, kind: DWORD(GCS_RESULTSTR)), !text.isEmpty {
                hasPreedit = false
                events(.ime(.commit(text)))
                return
            }
        }
        clearPreedit()
    }

    func cancelComposition() {
        isComposing = false
        clearPreedit()
    }

    private func clearPreedit() {
        guard hasPreedit else { return }
        hasPreedit = false
        events(.ime(.preedit("", cursor: nil)))
    }

    private func compositionString(_ context: HIMC, kind: DWORD) -> String? {
        let count = ImmGetCompositionStringW(context, kind, nil, 0)
        guard count >= 0, count.isMultiple(of: 2) else { return nil }
        if count == 0 { return "" }
        var units = [UInt16](repeating: 0, count: Int(count) / 2)
        let written = units.withUnsafeMutableBytes {
            ImmGetCompositionStringW(context, kind, $0.baseAddress, DWORD(count))
        }
        guard written >= 0 && written <= count else { return nil }
        return String(decoding: units.prefix(Int(written) / 2), as: UTF16.self)
    }

    private func utf8Cursor(in text: String, at utf16Offset: Int) -> Range<Int>? {
        let units = text.utf16
        guard utf16Offset <= units.count else { return nil }
        let index = units.index(units.startIndex, offsetBy: utf16Offset)
        guard let utf8Index = index.samePosition(in: text.utf8) else { return nil }
        let offset = text.utf8.distance(from: text.utf8.startIndex, to: utf8Index)
        return offset..<offset
    }
}
#endif
