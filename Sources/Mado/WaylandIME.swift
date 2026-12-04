#if os(Linux)
import CWayland

let waylandIMEContextByteLimit = 4000

final class WaylandIME {
    enum ProtocolVersion {
        case v1(OpaquePointer)
        case v3(OpaquePointer)
    }

    private unowned let owner: WaylandEventLoop
    private let seat: OpaquePointer
    private let device: ProtocolVersion
    private var focus: OpaquePointer?
    private var active: OpaquePointer?
    private var composing = false
    private var legacyCursor = -1
    private var legacyFocus: OpaquePointer?
    private var sentSerial: UInt32 = 0
    private var waitingForSerial = false
    private var needsState = false
    var pendingPreedit: (String, Int, Int)?
    var pendingCommit = ""
    var pendingDeletion: (Int, Int)?

    init(owner: WaylandEventLoop, seat: OpaquePointer, protocol device: ProtocolVersion) {
        self.owner = owner
        self.seat = seat
        self.device = device
        let context = Unmanaged.passUnretained(self).toOpaque()
        switch device {
        case .v1(let handle): zwp_text_input_v1_add_listener(handle, imeV1Listener, context)
        case .v3(let handle): zwp_text_input_v3_add_listener(handle, imeV3Listener, context)
        }
    }

    func destroy() {
        deactivate()
        switch device {
        case .v1(let handle): zwp_text_input_v1_destroy(handle)
        case .v3(let handle): zwp_text_input_v3_destroy(handle)
        }
    }

    func forgetWindow(_ surface: OpaquePointer) {
        if active == surface {
            if case .v1 = device { deactivate() }
            else { clearActive() }
        }
        if focus == surface { focus = nil }
    }

    func update(focus keyboardFocus: OpaquePointer?, changed: OpaquePointer?) {
        if case .v1 = device { focus = keyboardFocus }
        let window = owner.window(focus)
        let target = window?.imeEnabled == true ? window?.surface : nil
        if target != active {
            deactivate()
            guard let window, let target else { return }
            active = target
            switch device {
            case .v1(let handle): zwp_text_input_v1_activate(handle, seat, target)
            case .v3(let handle): zwp_text_input_v3_enable(handle)
            }
            sendState(for: window)
        } else if let window, changed == active, active != nil {
            if waitingForSerial { needsState = true }
            else { sendState(for: window) }
        }
    }

    func enter(_ address: UInt) {
        guard let surface = OpaquePointer(bitPattern: address) else { return }
        switch device {
        case .v1:
            legacyFocus = surface
            if active == surface, let window = owner.window(surface) { sendState(for: window) }
        case .v3:
            if focus != surface { clearActive() }
            focus = surface
            update(focus: nil, changed: nil)
        }
    }

    func leave(_ address: UInt?) {
        switch device {
        case .v3:
            guard focus.map({ UInt(bitPattern: $0) }) == address else { return }
            focus = nil
        case .v1:
            let previous = legacyFocus
            legacyFocus = nil
            guard active == previous else { return }
        }
        clearActive()
    }

    private func deactivate() {
        guard active != nil else { return }
        switch device {
        case .v1(let handle): zwp_text_input_v1_deactivate(handle, seat)
        case .v3(let handle):
            zwp_text_input_v3_disable(handle)
            zwp_text_input_v3_commit(handle)
            sentSerial &+= 1
        }
        clearActive()
    }

    private func clearActive() {
        if let window = owner.window(active) { clearPreedit(on: window) }
        active = nil
        pendingPreedit = nil
        pendingCommit = ""
        pendingDeletion = nil
        legacyCursor = -1
        waitingForSerial = false
        needsState = false
    }

    private func sendState(for window: WaylandWindow) {
        let context = window.imeContext.map(waylandIMEContext)
        let rectangle = window.imeArea.map { position, size in
            let scale = window.scaleFactor
            return (Int32(Double(position.x) / scale), Int32(Double(position.y) / scale),
                    Int32(clamping: Int((Double(size.width) / scale).rounded(.up))),
                    Int32(clamping: Int((Double(size.height) / scale).rounded(.up))))
        }
        sentSerial &+= 1
        switch device {
        case .v1(let handle):
            if let (text, start, end) = context { zwp_text_input_v1_set_surrounding_text(handle, text, end, start) }
            if let (x, y, w, h) = rectangle { zwp_text_input_v1_set_cursor_rectangle(handle, x, y, w, h) }
            zwp_text_input_v1_commit_state(handle, sentSerial)
        case .v3(let handle):
            if let (text, start, end) = context {
                zwp_text_input_v3_set_surrounding_text(handle, text, Int32(end), Int32(start))
            }
            if let (x, y, w, h) = rectangle { zwp_text_input_v3_set_cursor_rectangle(handle, x, y, w, h) }
            zwp_text_input_v3_commit(handle)
        }
    }

    func setLegacyCursor(_ position: Int) { if legacyFocus == active { legacyCursor = position } }

    func legacyPreedit(_ text: String) {
        if legacyFocus == active, let window = owner.window(active) {
            publishPreedit(text, legacyCursor, legacyCursor, on: window)
        }
        legacyCursor = -1
    }

    func legacyCommit(_ text: String) {
        guard legacyFocus == active else { return }
        pendingCommit = text
        legacyCursor = -1
        applyBatch()
    }

    func legacyDelete(index: Int, length: Int) {
        // The public event describes a range adjacent to the cursor.
        if legacyFocus == active, index <= 0, index + length >= 0 {
            pendingDeletion = (-index, index + length)
        }
    }

    func legacyKey(_ symbol: UInt32, pressed: Bool) {
        guard legacyFocus == active else { return }
        owner.window(active)?.emit(.keyboardInput(KeyEvent(nativeKeyCode: symbol, scanCode: 0,
            state: pressed ? .pressed : .released, isRepeat: false, modifiers: [])))
    }

    func done(_ serial: UInt32) {
        guard let window = owner.window(active) else { applyBatch(); return }
        waitingForSerial = serial != sentSerial
        applyBatch()
        if !waitingForSerial && needsState {
            needsState = false
            sendState(for: window)
        }
    }

    private func applyBatch() {
        defer { pendingCommit = ""; pendingPreedit = nil; pendingDeletion = nil }
        guard let window = owner.window(active) else { return }
        if pendingDeletion != nil || !pendingCommit.isEmpty || pendingPreedit == nil { clearPreedit(on: window) }
        if let (before, after) = pendingDeletion, before > 0 || after > 0 {
            window.emit(.ime(.deleteSurrounding(beforeBytes: before, afterBytes: after)))
        }
        if !pendingCommit.isEmpty { window.emit(.ime(.commit(pendingCommit))) }
        if let (text, start, end) = pendingPreedit { publishPreedit(text, start, end, on: window) }
    }

    private func clearPreedit(on window: WaylandWindow) {
        if composing { publishPreedit("", -1, -1, on: window) }
    }

    private func publishPreedit(_ text: String, _ start: Int, _ end: Int, on window: WaylandWindow) {
        var cursor: Range<Int>?
        if !text.isEmpty, text.imeIndex(atUTF8Offset: start) != nil, text.imeIndex(atUTF8Offset: end) != nil {
            cursor = min(start, end)..<max(start, end)
        }
        composing = !text.isEmpty
        window.emit(.ime(.preedit(text, cursor: cursor)))
    }
}

private func waylandIMEContext(_ context: IMESurroundingText) -> (String, UInt32, UInt32) {
    let limit = waylandIMEContextByteLimit
    let selection = context.selection
    let first = max(0, selection.lowerBound - (limit - selection.count) / 2)
    let last = min(first + limit, context.text.utf8.count)
    var start = first
    var end = last
    while context.text.imeIndex(atUTF8Offset: start) == nil { start += 1 }
    while context.text.imeIndex(atUTF8Offset: end) == nil { end -= 1 }
    let bytes = context.text.utf8
    let range = bytes.index(bytes.startIndex, offsetBy: start)..<bytes.index(bytes.startIndex, offsetBy: end)
    return (String(decoding: bytes[range], as: UTF8.self),
            UInt32(selection.lowerBound - start), UInt32(selection.upperBound - start))
}

private func withIME(_ context: UnsafeMutableRawPointer?, _ action: (WaylandIME) -> Void) {
    guard let context else { return }
    let ime = Unmanaged<WaylandIME>.fromOpaque(context).takeUnretainedValue()
    action(ime)
}

nonisolated(unsafe) private let imeV1Listener = waylandListener(zwp_text_input_v1_listener(
    enter: { context, _, surface in
        if let surface { let address = UInt(bitPattern: surface); withIME(context) { $0.enter(address) } }
    },
    leave: { context, _ in withIME(context) { $0.leave(nil) } },
    modifiers_map: { _, _, _ in },
    input_panel_state: { _, _, _ in },
    preedit_string: { context, _, _, text, _ in
        let value = text.map { String(cString: $0) } ?? ""
        withIME(context) { $0.legacyPreedit(value) }
    },
    preedit_styling: { _, _, _, _, _ in },
    preedit_cursor: { context, _, offset in withIME(context) { $0.setLegacyCursor(Int(offset)) } },
    commit_string: { context, _, _, text in
        let value = text.map { String(cString: $0) } ?? ""
        withIME(context) { $0.legacyCommit(value) }
    },
    cursor_position: { _, _, _, _ in },
    delete_surrounding_text: { context, _, index, length in
        withIME(context) { $0.legacyDelete(index: Int(index), length: Int(length)) }
    },
    keysym: { context, _, _, _, symbol, state, _ in
        withIME(context) { $0.legacyKey(symbol, pressed: state == UInt32(WL_KEYBOARD_KEY_STATE_PRESSED.rawValue)) }
    },
    language: { _, _, _, _ in },
    text_direction: { _, _, _, _ in }
))

nonisolated(unsafe) private let imeV3Listener = waylandListener(zwp_text_input_v3_listener(
    enter: { context, _, surface in
        if let surface { let address = UInt(bitPattern: surface); withIME(context) { $0.enter(address) } }
    },
    leave: { context, _, surface in
        let address = surface.map { UInt(bitPattern: $0) }
        withIME(context) { $0.leave(address) }
    },
    preedit_string: { context, _, text, start, end in
        let value = text.map { String(cString: $0) } ?? ""
        withIME(context) { $0.pendingPreedit = (value, Int(start), Int(end)) }
    },
    commit_string: { context, _, text in
        let value = text.map { String(cString: $0) } ?? ""
        withIME(context) { $0.pendingCommit = value }
    },
    delete_surrounding_text: { context, _, before, after in
        withIME(context) { $0.pendingDeletion = (Int(before), Int(after)) }
    },
    done: { context, _, serial in withIME(context) { $0.done(serial) } }
))
#endif
