#if os(Linux)
import CX11
import Foundation

final class X11FileDrop {
    private struct Drag {
        let id = UUID()
        let source: UInt
        let version: UInt32
        let formats: [String]
        var offered: LinuxDragActions
        var decision: LinuxDropDecision?
        var action: LinuxDragAction?
        var location: PhysicalPosition?
        var time: Time = 0

        var update: LinuxDragUpdate? {
            location.map { LinuxDragUpdate(id: id, position: $0, mimeTypes: formats, offeredActions: offered, action: action) }
        }
    }

    private struct Target: Equatable {
        let window: UInt
        let recipient: UInt
        let version: UInt32
    }

    private struct Position {
        let x: Int32
        let y: Int32
        let time: Time
        let action: LinuxDragAction
    }

    private struct Source {
        let window: UInt
        let root: UInt
        let button: UInt32
        let types: [UInt32]
        let actions: LinuxDragActions
        let preferred: LinuxDragAction
        let clipboard: X11Clipboard
        let reply: LinuxDragReply
        let hasKeyboardGrab: Bool
        let pointerDevice: Int32?
        unowned let origin: X11Window
        var target: Target?
        var accepted: LinuxDragAction?
        var awaitingStatus = false
        var pendingPosition: Position?
        var latestPosition: Position?
        var release: Time?
        var dropped = false
        var deadline: ContinuousClock.Instant?
    }

    private let display: OpaquePointer
    private let aware: Atom
    private let proxy: Atom
    private let enter: Atom
    private let position: Atom
    private let status: Atom
    private let leave: Atom
    private let drop: Atom
    private let finished: Atom
    private let typeList: Atom
    private let actionList: Atom
    private let selection: Atom
    private let copy: Atom
    private let move: Atom
    private let link: Atom
    private let atomType: Atom
    private let windowType: Atom
    private var drags: [UInt: Drag] = [:]
    private var source: Source?

    init(display: OpaquePointer) {
        self.display = display
        aware = XInternAtom(display, "XdndAware", 0)
        proxy = XInternAtom(display, "XdndProxy", 0)
        enter = XInternAtom(display, "XdndEnter", 0)
        position = XInternAtom(display, "XdndPosition", 0)
        status = XInternAtom(display, "XdndStatus", 0)
        leave = XInternAtom(display, "XdndLeave", 0)
        drop = XInternAtom(display, "XdndDrop", 0)
        finished = XInternAtom(display, "XdndFinished", 0)
        typeList = XInternAtom(display, "XdndTypeList", 0)
        actionList = XInternAtom(display, "XdndActionList", 0)
        selection = XInternAtom(display, "XdndSelection", 0)
        copy = XInternAtom(display, "XdndActionCopy", 0)
        move = XInternAtom(display, "XdndActionMove", 0)
        link = XInternAtom(display, "XdndActionLink", 0)
        atomType = XInternAtom(display, "ATOM", 0)
        windowType = XInternAtom(display, "WINDOW", 0)
    }

    func register(_ window: UInt) {
        var version: UInt32 = 5
        _ = mado_clipboard_change_property(display, window, aware, atomType, 32, 1, &version)
    }

    func forget(_ window: UInt) {
        drags.removeValue(forKey: window)
        if source?.window == window { cancel() }
    }

    func handle(_ message: inout XClientMessageEvent, window: X11Window,
                request: @escaping (Atom, Atom, Time, @escaping LinuxDataReply) -> Void) -> Bool {
        guard message.format == 32 else { return false }
        let sender = UInt(mado_client_data_word(&message, 0))
        let target = window.id
        if message.message_type == enter {
            if let previous = drags.removeValue(forKey: target), previous.location != nil {
                window.emit(.linuxDragLeft(previous.id))
            }
            let flags = mado_client_data_word(&message, 1)
            let version = flags >> 24
            guard sender != 0 && version >= 3 else { return true }
            let mimeAtoms = flags & 1 != 0 ? words(sender, typeList, atomType, capacity: 4096)
                : (2...4).map { mado_client_data_word(&message, Int32($0)) }
            let formats = mimeAtoms.compactMap { atom -> String? in
                guard atom != 0, let name = mado_x11_atom_name(display, Atom(atom)) else { return nil }
                defer { free(name) }
                return String(validatingCString: name)
            }
            let offered = words(sender, actionList, atomType, capacity: 16).reduce(into: LinuxDragActions()) { result, raw in
                if let action = actionForAtom(Atom(raw)) { result.insert(LinuxDragActions(action)) }
            }
            drags[target] = Drag(source: sender, version: min(version, 5), formats: Set(formats).sorted(), offered: offered)
            return true
        }
        guard message.message_type == position || message.message_type == leave || message.message_type == drop else {
            return false
        }
        guard var drag = drags[target], drag.source == sender else { return true }
        switch message.message_type {
        case position:
            let first = drag.location == nil
            let coordinates = mado_client_data_word(&message, 2)
            var x: Int32 = 0, y: Int32 = 0
            var child: UInt = 0
            XTranslateCoordinates(display, window.root, target,
                                  Int32(Int16(truncatingIfNeeded: coordinates >> 16)),
                                  Int32(Int16(truncatingIfNeeded: coordinates)), &x, &y, &child)
            drag.location = PhysicalPosition(x: x, y: y)
            drag.time = Time(mado_client_data_word(&message, 3))
            let proposed = actionForAtom(Atom(mado_client_data_word(&message, 4)))
            let compatible = drag.offered.isEmpty
                ? LinuxDragActions.copy.union(proposed.map(LinuxDragActions.init) ?? [])
                : drag.offered
            drag.action = proposed
            guard let update = drag.update else { return true }
            let offer = LinuxDragUpdate(id: update.id, position: update.position, mimeTypes: update.mimeTypes,
                                       offeredActions: compatible, action: proposed)
            let decision: LinuxDropDecision?
            if let handler = window.linuxDropHandler { decision = handler(offer) }
            else {
                decision = window.dropFormats.first(where: drag.formats.contains).map {
                    LinuxDropDecision(mimeTypes: [$0], actions: LinuxDragActions(window.dropAction))
                }
            }
            guard window.nativeHandle != nil, drags[target]?.id == drag.id else { return true }
            drag.decision = decision?.filtered(to: drag.formats, supported: compatible)
            drag.action = proposed.flatMap { drag.decision?.actions.containsAction($0) == true ? $0 : nil }
                ?? drag.decision?.preferredAction
            drags[target] = drag
            window.emit(first ? .linuxDragEntered(offer) : .linuxDragMoved(offer))
            mado_x11_client_message(display, sender, status, word(target), drag.action == nil ? 2 : 3, 0, 0,
                                    drag.action.map { word(actionAtom($0)) } ?? 0)
        case leave:
            drags.removeValue(forKey: target)
            if drag.location != nil { window.emit(.linuxDragLeft(drag.id)) }
        case drop:
            drags.removeValue(forKey: target)
            guard let decision = drag.decision, let update = drag.update, let action = drag.action else {
                complete(drag, target: target, action: nil)
                if drag.location != nil { window.emit(.linuxDragLeft(drag.id)) }
                return true
            }
            let time = Time(mado_client_data_word(&message, 2))
            collectLinuxDrop(decision.mimeTypes, receive: { [weak self, weak window] mime, reply in
                guard let self, window?.nativeHandle != nil else { reply(.success(nil)); return }
                request(self.selection, XInternAtom(self.display, mime, 0), time, reply)
            }) { [weak self, weak window] items in
                guard let items, let window, window.nativeHandle != nil else {
                    self?.complete(drag, target: target, action: nil)
                    window?.emit(.linuxDragLeft(drag.id))
                    return
                }
                self?.complete(drag, target: target, action: action)
                window.emit(.linuxDragDropped(LinuxDrop(drag: update, items: items, action: action)))
                if let files = items.first(where: { $0.mimeType == "text/uri-list" }) {
                    let paths = filePathsFromURIList(linuxTransferText(files.data))
                    if !paths.isEmpty { window.emit(.filesDropped(paths)) }
                }
            }
        default: break
        }
        return true
    }

    func requestDragData(_ id: UUID, mime: String, clipboard: X11Clipboard, _ reply: @escaping LinuxDataReply) {
        guard let drag = drags.values.first(where: { $0.id == id }), drag.formats.contains(mime) else {
            reply(.success(nil))
            return
        }
        clipboard.previewDrop(selection: selection, target: XInternAtom(display, mime, 0), time: drag.time, reply: reply)
    }

    func start(on window: X11Window, payload: LinuxDragPayload, actions: LinuxDragActions, preferred: LinuxDragAction,
               icon: LinuxDragIcon?,
               clipboard: X11Clipboard, reply: @escaping LinuxDragReply) throws {
        guard source == nil, window.nativeHandle != nil, let press = window.dragPress else {
            throw MadoError.operationUnavailable("X11 drag requires an active pointer press")
        }
        let supported: LinuxDragActions = [.copy, .move, .link]
        guard actions.isSubset(of: supported), actions.containsAction(preferred) else {
            throw MadoError.operationUnavailable("X11 drag actions require copy, move or link")
        }
        let cursor: Cursor
        if let icon {
            cursor = mado_x11_drag_cursor(display, icon.image.rgba, icon.image.size.width, icon.image.size.height,
                                          icon.offset.x, icon.offset.y)
            guard cursor != 0 else { throw MadoError.operationUnavailable("X11 drag icon") }
        } else { cursor = 0 }
        defer { if cursor != 0 { XFreeCursor(display, cursor) } }
        let device = window.dragPressDevice
        let grab: Int32
        if let device { grab = mado_x11_grab_drag_pointer(display, device, window.id, press.time, cursor) }
        else {
            let mask = UInt32(ButtonReleaseMask | PointerMotionMask)
            grab = XGrabPointer(display, window.id, 0, mask, GrabModeAsync, GrabModeAsync, 0, cursor, press.time)
        }
        guard grab == GrabSuccess else {
            throw MadoError.systemCall(device == nil ? "XGrabPointer" : "XIGrabDevice", code: UInt32(bitPattern: grab))
        }
        do {
            try clipboard.ownSelection(selection, on: window.id, time: press.time, payload: payload)
        } catch {
            ungrabPointer(device, time: 0)
            throw error
        }
        let types = payload.mimeTypes.map { word(XInternAtom(display, $0, 0)) }
        if types.count > 3 {
            _ = types.withUnsafeBytes {
                mado_clipboard_change_property(display, window.id, typeList, atomType, 32, UInt32(types.count), $0.baseAddress)
            }
        }
        let actionAtoms: [UInt32] = [LinuxDragAction.copy, .move, .link]
            .filter(actions.containsAction).map { word(actionAtom($0)) }
        _ = actionAtoms.withUnsafeBytes {
            mado_clipboard_change_property(display, window.id, actionList, atomType, 32, UInt32(actionAtoms.count), $0.baseAddress)
        }
        let keyboard = XGrabKeyboard(display, window.id, 0, GrabModeAsync, GrabModeAsync, press.time) == GrabSuccess
        source = Source(window: window.id, root: press.root, button: press.button, types: types,
                        actions: actions, preferred: preferred, clipboard: clipboard, reply: reply, hasKeyboardGrab: keyboard,
                        pointerDevice: device, origin: window)
        updatePosition(x: press.x_root, y: press.y_root, time: press.time, modifiers: press.state)
    }

    func handleSource(_ event: inout XEvent) {
        guard let source else { return }
        switch event.type {
        case MotionNotify where event.xmotion.window == source.window && source.release == nil:
            updatePosition(x: event.xmotion.x_root, y: event.xmotion.y_root, time: event.xmotion.time, modifiers: event.xmotion.state)
        case ButtonRelease:
            releaseButton(on: event.xbutton.window, button: event.xbutton.button, time: event.xbutton.time)
        case KeyPress, KeyRelease:
            guard event.xkey.window == source.window, source.release == nil else { return }
            let symbol = XLookupKeysym(&event.xkey, 0)
            if event.type == KeyPress && symbol == UInt(XK_Escape) { cancel(); return }
            let mask: UInt32 = switch symbol {
            case UInt(XK_Control_L), UInt(XK_Control_R): UInt32(ControlMask)
            case UInt(XK_Shift_L), UInt(XK_Shift_R): UInt32(ShiftMask)
            default: 0
            }
            if mask != 0, let point = source.latestPosition {
                let modifiers = event.type == KeyPress ? event.xkey.state | mask : event.xkey.state & ~mask
                updatePosition(x: point.x, y: point.y, time: event.xkey.time, modifiers: modifiers)
            }
        case ClientMessage where event.xclient.window == source.window && event.xclient.format == 32:
            guard let target = source.target, UInt(mado_client_data_word(&event.xclient, 0)) == target.window else { return }
            if event.xclient.message_type == status && !source.dropped {
                let accepted = mado_client_data_word(&event.xclient, 1) & 1 != 0
                let action = actionForAtom(Atom(mado_client_data_word(&event.xclient, 4)))
                var next = source
                next.accepted = accepted ? action.flatMap { source.actions.containsAction($0) ? $0 : nil } : nil
                next.awaitingStatus = false
                if let pending = next.pendingPosition {
                    next.pendingPosition = nil
                    next.awaitingStatus = sendPosition(pending, to: target, source: next)
                }
                self.source = next
                if next.release != nil && !next.awaitingStatus { sendDrop() }
            } else if event.xclient.message_type == finished && source.dropped {
                if target.version < 5 { finish(source.accepted) }
                else {
                    let accepted = mado_client_data_word(&event.xclient, 1) & 1 != 0
                    let action = actionForAtom(Atom(mado_client_data_word(&event.xclient, 2)))
                    finish(accepted ? action.flatMap { source.actions.containsAction($0) ? $0 : nil } : nil)
                }
            }
        case SelectionClear where event.xselectionclear.selection == selection && event.xselectionclear.window == source.window:
            cancel()
        default: break
        }
    }

    func releaseButton(on window: UInt, button: UInt32, time: Time) {
        guard let source, source.release == nil, source.window == window, source.button == button else { return }
        self.source?.release = time
        self.source?.deadline = .now.advanced(by: .seconds(2))
        source.origin.clearDragPress(button)
        ungrabPointer(source.pointerDevice, time: time)
        if source.hasKeyboardGrab { XUngrabKeyboard(display, time) }
        if !source.awaitingStatus { sendDrop() }
    }

    func movePointer(on window: UInt, x: Int32, y: Int32, time: Time, modifiers: UInt32) {
        guard let source, source.release == nil, source.window == window, source.pointerDevice != nil else { return }
        updatePosition(x: x, y: y, time: time, modifiers: modifiers)
    }

    private func ungrabPointer(_ device: Int32?, time: Time) {
        if let device { XIUngrabDevice(display, device, time) }
        else { XUngrabPointer(display, time) }
    }

    var timeUntilExpiration: Duration? { source?.deadline.map { max(.zero, ContinuousClock.now.duration(to: $0)) } }

    func expire() {
        if let deadline = source?.deadline, deadline <= .now { cancel() }
    }

    func cancel() {
        if let source, let target = source.target, !source.dropped { _ = send(to: target, type: leave, source.window) }
        finish(nil)
    }

    private func finish(_ action: LinuxDragAction?) {
        guard let source else { return }
        self.source = nil
        if source.release == nil {
            ungrabPointer(source.pointerDevice, time: 0)
            if source.hasKeyboardGrab { XUngrabKeyboard(display, 0) }
        }
        source.clipboard.releaseSelection(selection, on: source.window)
        XFlush(display)
        source.reply(action)
    }

    private func updatePosition(x: Int32, y: Int32, time: Time, modifiers: UInt32) {
        guard var source else { return }
        let target = targetUnderPointer(root: source.root)
        if target != source.target {
            if let old = source.target { _ = send(to: old, type: leave, source.window) }
            source.target = target
            source.accepted = nil
            source.awaitingStatus = false
            source.pendingPosition = nil
            if let target {
                let types = source.types + [0, 0, 0]
                _ = send(to: target, type: enter, source.window, target.version << 24 | (source.types.count > 3 ? 1 : 0),
                         types[0], types[1], types[2])
            }
        }
        let desired: LinuxDragAction = switch modifiers & UInt32(ControlMask | ShiftMask) {
        case UInt32(ControlMask | ShiftMask): .link
        case UInt32(ControlMask): .copy
        case UInt32(ShiftMask): .move
        default: source.preferred
        }
        let current = Position(x: x, y: y, time: time, action: source.actions.containsAction(desired) ? desired : source.preferred)
        source.latestPosition = current
        if let target {
            if source.awaitingStatus { source.pendingPosition = current }
            else { source.awaitingStatus = sendPosition(current, to: target, source: source) }
        }
        self.source = source
    }

    private func sendPosition(_ point: Position, to target: Target, source: Source) -> Bool {
        let coordinates = UInt32(UInt16(truncatingIfNeeded: point.x)) << 16 | UInt32(UInt16(truncatingIfNeeded: point.y))
        return send(to: target, type: position, source.window, 0, coordinates, word(point.time), word(actionAtom(point.action)))
    }

    private func sendDrop() {
        guard let source, let time = source.release else { return }
        guard let target = source.target, source.accepted != nil,
              send(to: target, type: drop, source.window, 0, word(time)) else { cancel(); return }
        self.source?.dropped = true
        self.source?.deadline = .now.advanced(by: .seconds(15))
    }

    private func targetUnderPointer(root: UInt) -> Target? {
        var current = mado_x11_pointer_child(display, root)
        var target: Target?
        for _ in 0..<64 {
            guard current != 0 else { break }
            let proxyWindow = words(current, proxy, windowType).first.map(UInt.init)
            let recipient: UInt
            if let proxyWindow, words(proxyWindow, proxy, windowType).first == word(proxyWindow) {
                recipient = proxyWindow
            } else {
                recipient = current
            }
            if let version = words(recipient, aware, atomType).first, version >= 3 {
                target = Target(window: current, recipient: recipient, version: min(version, 5))
            }
            current = mado_x11_pointer_child(display, current)
        }
        return target
    }

    private func words(_ window: UInt, _ property: Atom, _ type: Atom, capacity: Int = 1) -> [UInt32] {
        var result = [UInt32](repeating: 0, count: capacity)
        let count = mado_x11_read_words(display, window, property, type, &result, UInt32(capacity))
        return Array(result.prefix(Int(count)))
    }

    private func actionAtom(_ action: LinuxDragAction) -> Atom {
        switch action {
        case .copy: copy
        case .move: move
        case .link: link
        case .ask: 0
        }
    }

    private func actionForAtom(_ atom: Atom) -> LinuxDragAction? {
        switch atom {
        case copy: .copy
        case move: .move
        case link: .link
        default: nil
        }
    }
    private func word(_ value: UInt) -> UInt32 { UInt32(truncatingIfNeeded: value) }

    private func send(to target: Target, type: Atom, _ window: UInt,
                      _ b: UInt32 = 0, _ c: UInt32 = 0, _ d: UInt32 = 0, _ e: UInt32 = 0) -> Bool {
        mado_x11_deliver_client_message(display, target.recipient, target.window, type, word(window), b, c, d, e) != 0
    }

    private func complete(_ drag: Drag, target: UInt, action: LinuxDragAction?) {
        let accepted = drag.version >= 5 ? action : nil
        mado_x11_client_message(display, drag.source, finished, word(target), accepted == nil ? 0 : 1,
                                accepted.map { word(actionAtom($0)) } ?? 0, 0, 0)
    }
}
#endif
