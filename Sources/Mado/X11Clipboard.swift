#if os(Linux)
import CX11
import Foundation

final class X11Clipboard {
    private struct Incoming {
        let selection: Atom
        let time: Time
        let destroyRequestor: Bool
        let fallback: [Atom]
        var fallbackIndex = 0
        var target: Atom
        var incremental = false
        var incrementalType: Atom?
        var incrementalFormat: Int32?
        var bytes: [UInt8] = []
        var deadline: ContinuousClock.Instant
        let reply: (Result<Property?, MadoError>) -> Void
    }

    private struct TransferKey: Hashable {
        let window: UInt
        let property: Atom
    }

    private struct Outgoing {
        let type: Atom
        let bytes: [UInt8]
        var sent = 0
        var deadline: ContinuousClock.Instant
    }

    private struct Property {
        let type: Atom
        let format: Int32
        let bytes: [UInt8]

        var words: [UInt32] {
            guard format == 32 else { return [] }
            return bytes.withUnsafeBytes { bytes in
                stride(from: 0, to: bytes.count, by: 4).map { bytes.loadUnaligned(fromByteOffset: $0, as: UInt32.self) }
            }
        }
    }

    private struct Selection {
        let window: UInt
        let time: Time
        let items: [Atom: String]
        let payload: LinuxDragPayload
    }

    private let display: OpaquePointer
    private let root: UInt
    private let owner: UInt
    private let selection: Atom
    private let primarySelection: Atom
    private let targetList: Atom
    private let multiple: Atom
    private let atomPair: Atom
    private let timestamp: Atom
    private let timestampProperty: Atom
    private let latin1: Atom
    private let increment: Atom
    private let receiveProperty: Atom
    private let atomType: Atom
    private let integerType: Atom
    private let chunkSize: Int
    private var selections: [Atom: Selection] = [:]
    private var incoming: [UInt: Incoming] = [:]
    private var outgoing: [TransferKey: Outgoing] = [:]
    private var savedEventMasks: [UInt: UInt32] = [:]

    init(display: OpaquePointer) throws(MadoError) {
        self.display = display
        root = XRootWindow(display, XDefaultScreen(display))
        owner = XCreateSimpleWindow(display, root, 0, 0, 1, 1, 0, 0, 0)
        guard owner != 0 else { throw .systemCall("XCreateSimpleWindow", code: 0) }
        XSelectInput(display, owner, PropertyChangeMask)
        selection = XInternAtom(display, "CLIPBOARD", 0)
        primarySelection = XInternAtom(display, "PRIMARY", 0)
        targetList = XInternAtom(display, "TARGETS", 0)
        multiple = XInternAtom(display, "MULTIPLE", 0)
        atomPair = XInternAtom(display, "ATOM_PAIR", 0)
        timestamp = XInternAtom(display, "TIMESTAMP", 0)
        timestampProperty = XInternAtom(display, "MADO_CLIPBOARD_TIME", 0)
        latin1 = XInternAtom(display, "STRING", 0)
        increment = XInternAtom(display, "INCR", 0)
        receiveProperty = XInternAtom(display, "MADO_SELECTION_DATA", 0)
        atomType = XInternAtom(display, "ATOM", 0)
        integerType = XInternAtom(display, "INTEGER", 0)
        chunkSize = min(64 * 1024, max(1, (XMaxRequestSize(display) - 6) * 4))
    }

    func setText(_ text: String) throws(MadoError) { try setItems(linuxClipboardTextItems(text)) }

    func setItems(_ items: [String: Data], selection kind: LinuxSelection = .clipboard) throws(MadoError) {
        try ownSelection(selectionAtom(kind), on: owner, time: serverTime(), payload: LinuxDragPayload(items: items))
    }

    func serverTime() -> Time {
        // A property change gives us server time even when copying outside an input callback.
        XChangeProperty(display, owner, timestampProperty, integerType, 8, PropModeAppend, nil, 0)
        var event = XEvent()
        repeat { XWindowEvent(display, owner, PropertyChangeMask, &event) }
        while event.type != PropertyNotify || event.xproperty.atom != timestampProperty
        return event.xproperty.time
    }

    func ownSelection(_ selection: Atom, on window: UInt, time: Time, payload: LinuxDragPayload) throws(MadoError) {
        let items = Dictionary(uniqueKeysWithValues: payload.mimeTypes.map { (XInternAtom(display, $0, 0), $0) })
        guard ![targetList, timestamp, multiple, increment].contains(where: { items[$0] != nil }) else {
            throw .operationUnavailable("Reserved X11 selection target")
        }
        XSetSelectionOwner(display, selection, window, time)
        guard XGetSelectionOwner(display, selection) == window else {
            throw .systemCall("XSetSelectionOwner", code: 0)
        }
        selections[selection] = Selection(window: window, time: time, items: items, payload: payload)
    }

    func releaseSelection(_ selection: Atom, on window: UInt) {
        guard selections[selection]?.window == window else { return }
        selections.removeValue(forKey: selection)
        if XGetSelectionOwner(display, selection) == window { XSetSelectionOwner(display, selection, 0, 0) }
    }

    func requestText(_ reply: @escaping LinuxTextReply) {
        let names: [String] = ["UTF8_STRING", "text/plain;charset=utf-8", "text/plain", "STRING"]
        let targets = names.map { name in XInternAtom(display, name, 0) }
        requestSelection(targets) { [latin1] result in
            reply(result.map { $0.map { linuxTransferText(Data($0.bytes), isLatin1: $0.type == latin1) } })
        }
    }

    func requestData(_ format: String, selection kind: LinuxSelection, _ reply: @escaping LinuxDataReply) {
        let target = XInternAtom(display, format, 0)
        requestSelection([target], selection: kind) { result in reply(result.map { $0.map { Data($0.bytes) } }) }
    }

    func requestFormats(_ kind: LinuxSelection, _ reply: @escaping LinuxFormatsReply) {
        requestSelection([targetList], selection: kind) { [weak self] result in
            reply(result.map { self?.formatNames($0?.words.map { Atom($0) } ?? []) ?? [] })
        }
    }

    private func formatNames(_ targets: [Atom]) -> [String] {
        targets.compactMap { target in
            guard ![targetList, timestamp, multiple, increment].contains(target),
                  let name = mado_x11_atom_name(display, target) else { return nil }
            defer { free(name) }
            return String(validatingCString: name)
        }.sorted()
    }

    private func selectionAtom(_ selection: LinuxSelection) -> Atom { selection == .clipboard ? self.selection : primarySelection }

    private func requestSelection(_ targets: [Atom], selection kind: LinuxSelection = .clipboard,
                                  _ reply: @escaping (Result<Property?, MadoError>) -> Void) {
        guard let target = targets.first else { reply(.success(nil)); return }
        let selection = selectionAtom(kind)
        let currentOwner = XGetSelectionOwner(display, selection)
        if currentOwner == owner, let source = selections[selection] {
            let items = source.items
            if target == targetList {
                let words = items.keys.map { UInt32(truncatingIfNeeded: $0) }
                reply(.success(Property(type: atomType, format: 32, bytes: words.withUnsafeBytes(Array.init))))
            } else if let offered = targets.first(where: { items[$0] != nil }), let mime = items[offered],
                      let data = source.payload.data(for: mime) {
                reply(.success(Property(type: offered, format: 8, bytes: Array(data))))
            } else {
                reply(.success(nil))
            }
        } else if currentOwner == 0 {
            reply(.success(nil))
        } else {
            // Separate requestors identify concurrent replies even when the owner sends no property.
            guard let window = makeRequestor() else {
                reply(.failure(.systemCall("XCreateSimpleWindow", code: 0)))
                return
            }
            let request = Incoming(selection: selection, time: 0, destroyRequestor: true,
                                   fallback: Array(targets.dropFirst()), target: target, deadline: nextDeadline(), reply: reply)
            incoming[window] = request
            convert(window, request)
        }
    }

    private func makeRequestor() -> UInt? {
        let window = XCreateSimpleWindow(display, root, 0, 0, 1, 1, 0, 0, 0)
        guard window != 0 else { return nil }
        XSelectInput(display, window, PropertyChangeMask)
        return window
    }

    func previewDrop(selection: Atom, target: Atom, time: Time, reply: @escaping LinuxDataReply) {
        guard let window = makeRequestor() else { reply(.failure(.systemCall("XCreateSimpleWindow", code: 0))); return }
        let request = Incoming(selection: selection, time: time, destroyRequestor: true, fallback: [], target: target,
                               deadline: nextDeadline(), reply: { reply($0.map { $0.map { Data($0.bytes) } }) })
        incoming[window] = request
        convert(window, request)
    }

    func requestDrop(on window: UInt, selection: Atom, target: Atom, time: Time, reply: @escaping LinuxDataReply) {
        guard incoming[window] == nil else {
            reply(.failure(.operationUnavailable("Another X11 drop on this window")))
            return
        }
        XDeleteProperty(display, window, receiveProperty)
        let request = Incoming(selection: selection, time: time, destroyRequestor: false,
                               fallback: [], target: target, deadline: nextDeadline(),
                               reply: { reply($0.map { $0.map { Data($0.bytes) } }) })
        incoming[window] = request
        convert(window, request)
    }

    func cancelDrop(on window: UInt) {
        guard incoming[window]?.destroyRequestor == false,
              let request = incoming.removeValue(forKey: window) else { return }
        request.reply(.failure(.eventLoopInactive))
    }

    var timeUntilExpiration: Duration? {
        let next = (incoming.values.map(\.deadline) + outgoing.values.map(\.deadline)).min()
        return next.map { max(.zero, ContinuousClock.now.duration(to: $0)) }
    }

    func expireRequests() {
        let now = ContinuousClock.now
        for window in incoming.filter({ $0.value.deadline <= now }).keys {
            finish(window, .failure(.clipboardRequestTimedOut))
        }
        for key in outgoing.filter({ $0.value.deadline <= now }).keys { stopSending(key) }
    }

    func close() {
        for key in Array(outgoing.keys) { stopSending(key) }
        for (window, request) in incoming where request.destroyRequestor { XDestroyWindow(display, window) }
        incoming.removeAll()
        XDestroyWindow(display, owner)
    }

    func handleEvent(_ event: inout XEvent) -> Bool {
        switch event.type {
        case SelectionRequest where selections[event.xselectionrequest.selection]?.window == event.xselectionrequest.owner:
            respond(to: &event.xselectionrequest)
            return true
        case SelectionClear where selections[event.xselectionclear.selection]?.window == event.xselectionclear.window:
            let lost = event.xselectionclear.selection
            if XGetSelectionOwner(display, lost) != event.xselectionclear.window { selections.removeValue(forKey: lost) }
            return true
        case SelectionNotify where incoming[event.xselection.requestor] != nil:
            handleReply(event.xselection)
            return true
        case PropertyNotify:
            let property = event.xproperty
            if property.atom == receiveProperty && incoming[property.window] != nil {
                if property.state == PropertyNewValue { receiveChunk(on: property.window) }
                return true
            }
            let key = TransferKey(window: property.window, property: property.atom)
            if property.state == PropertyDelete && outgoing[key] != nil {
                sendChunk(for: key)
                return true
            }
        case DestroyNotify:
            let window = event.xdestroywindow.window
            if savedEventMasks.removeValue(forKey: window) != nil {
                outgoing = outgoing.filter { $0.key.window != window }
            }
        default: break
        }
        return false
    }

    private func nextDeadline() -> ContinuousClock.Instant { .now.advanced(by: .seconds(5)) }

    private func convert(_ window: UInt, _ request: Incoming) {
        XConvertSelection(display, request.selection, request.target, receiveProperty, window, request.time)
        XFlush(display)
    }

    private func finish(_ window: UInt, _ result: Result<Property?, MadoError>) {
        guard let request = incoming.removeValue(forKey: window) else { return }
        if request.destroyRequestor { XDestroyWindow(display, window) }
        XFlush(display)
        request.reply(result)
    }

    private func handleReply(_ event: XSelectionEvent) {
        let window = event.requestor
        guard var request = incoming[window], event.selection == request.selection, event.target == request.target else { return }
        if event.property == 0 {
            if request.fallbackIndex < request.fallback.count {
                request.target = request.fallback[request.fallbackIndex]
                request.fallbackIndex += 1
                request.deadline = nextDeadline()
                incoming[window] = request
                convert(window, request)
            } else {
                finish(window, .success(nil))
            }
            return
        }
        guard event.property == receiveProperty else { return }
        do {
            let property = try readProperty(on: window)
            if property.type == increment && property.format == 32 {
                request.incremental = true
                request.deadline = nextDeadline()
                incoming[window] = request
            } else {
                finish(window, .success(accepts(property, request: request) ? property : nil))
            }
        } catch { finish(window, .failure(error)) }
    }

    private func receiveChunk(on window: UInt) {
        guard var request = incoming[window], request.incremental else { return }
        do {
            let property = try readProperty(on: window)
            guard accepts(property, request: request) else {
                finish(window, .success(nil))
                return
            }
            if request.incrementalType == nil {
                request.incrementalType = property.type
                request.incrementalFormat = property.format
            }
            guard property.type == request.incrementalType, property.format == request.incrementalFormat else {
                finish(window, .success(nil))
                return
            }
            if property.bytes.isEmpty {
                finish(window, .success(Property(type: property.type, format: property.format, bytes: request.bytes)))
            } else {
                guard request.bytes.count <= clipboardByteLimit - property.bytes.count else {
                    finish(window, .failure(.clipboardTextTooLarge))
                    return
                }
                // Remove the stored copy before appending to keep growth amortized.
                incoming.removeValue(forKey: window)
                request.bytes += property.bytes
                request.deadline = nextDeadline()
                incoming[window] = request
            }
        } catch { finish(window, .failure(error)) }
    }

    private func readProperty(on window: UInt, atom: Atom? = nil, delete: Int32 = 1) throws(MadoError) -> Property {
        var error: UInt32 = 0
        let maxWords = UInt32(atom == nil ? clipboardByteLimit / 4 : 8192)
        guard let property = mado_x11_get_transfer_property(display, window, atom ?? receiveProperty, delete, maxWords, &error) else {
            throw .systemCall("xcb_get_property", code: error)
        }
        defer { free(property) }
        guard property.pointee.bytes_after == 0 else { throw .clipboardTextTooLarge }
        let count = Int(xcb_get_property_value_length(property))
        let value = xcb_get_property_value(property)?.assumingMemoryBound(to: UInt8.self)
        let bytes = Array(UnsafeBufferPointer(start: value, count: count))
        return Property(type: Atom(property.pointee.type), format: Int32(property.pointee.format), bytes: bytes)
    }

    private func accepts(_ property: Property, request: Incoming) -> Bool {
        if request.target == targetList { return property.format == 32 && property.type == atomType }
        return property.format == 8 && property.type == request.target
    }

    private func respond(to request: inout XSelectionRequestEvent) {
        let property = request.property == 0 ? request.target : request.property
        let key = TransferKey(window: request.requestor, property: property)
        var success = false
        if let source = selections[request.selection],
           request.time == 0 || Int32(bitPattern: UInt32(truncatingIfNeeded: request.time &- source.time)) >= 0 {
            if request.target == multiple {
                if request.property != 0,
                   let pairs = try? readProperty(on: request.requestor, atom: property, delete: 0),
                   pairs.type == atomPair, pairs.format == 32, pairs.bytes.count % 8 == 0 {
                    var words = pairs.words
                    for index in stride(from: 0, to: words.count, by: 2) {
                        let destination = Atom(words[index + 1])
                        let destinationKey = TransferKey(window: key.window, property: destination)
                        if destination == 0 || destination == property || !writeTarget(Atom(words[index]), to: destinationKey, source: source) {
                            words[index + 1] = 0
                        }
                    }
                    success = writeWords(words, type: atomPair, to: key)
                }
            } else {
                success = writeTarget(request.target, to: key, source: source)
            }
        }
        if mado_clipboard_notify(display, &request, success ? property : 0) == 0 && success {
            stopSending(key)
        }
    }

    private func writeTarget(_ target: Atom, to key: TransferKey, source: Selection) -> Bool {
        guard outgoing[key] == nil else { return false }
        if target == targetList {
            let targets = [targetList, timestamp, multiple] + source.items.keys.sorted()
            return writeWords(targets.map { UInt32(truncatingIfNeeded: $0) }, type: atomType, to: key)
        }
        if target == timestamp {
            return writeWords([UInt32(truncatingIfNeeded: source.time)], type: integerType, to: key)
        }
        guard let mime = source.items[target], let data = source.payload.data(for: mime) else { return false }
        return send(Array(data), type: target, to: key)
    }

    private func send(_ bytes: [UInt8], type: Atom, to key: TransferKey) -> Bool {
        if bytes.count <= chunkSize {
            return bytes.withUnsafeBytes { writeBytes($0, type: type, to: key) }
        }
        if savedEventMasks[key.window] == nil {
            var oldMask: UInt32 = 0
            let clipMask = UInt32(PropertyChangeMask | StructureNotifyMask)
            guard mado_clipboard_get_event_mask(display, key.window, &oldMask) != 0,
                  mado_clipboard_set_event_mask(display, key.window, oldMask | clipMask) != 0 else { return false }
            savedEventMasks[key.window] = oldMask
        }
        outgoing[key] = Outgoing(type: type, bytes: bytes, deadline: nextDeadline())
        if writeWords([UInt32(bytes.count)], type: increment, to: key) { return true }
        stopSending(key)
        return false
    }

    private func sendChunk(for key: TransferKey) {
        guard var transfer = outgoing[key] else { return }
        let length = min(chunkSize, transfer.bytes.count - transfer.sent)
        let sent = transfer.bytes.withUnsafeBytes { bytes in
            writeBytes(UnsafeRawBufferPointer(rebasing: bytes[transfer.sent..<(transfer.sent + length)]),
                       type: transfer.type, to: key)
        }
        if !sent || length == 0 {
            stopSending(key)
        } else {
            transfer.sent += length
            transfer.deadline = nextDeadline()
            outgoing[key] = transfer
        }
    }

    private func stopSending(_ key: TransferKey) {
        outgoing.removeValue(forKey: key)
        if !outgoing.keys.contains(where: { $0.window == key.window }),
           let previousMask = savedEventMasks.removeValue(forKey: key.window) {
            mado_clipboard_set_event_mask(display, key.window, previousMask)
        }
    }

    private func writeBytes(_ bytes: UnsafeRawBufferPointer, type: Atom, to key: TransferKey) -> Bool {
        mado_clipboard_change_property(display, key.window, key.property, type, 8,
                                       UInt32(bytes.count), bytes.baseAddress) != 0
    }

    private func writeWords(_ words: [UInt32], type: Atom, to key: TransferKey) -> Bool {
        words.withUnsafeBytes { bytes in
            mado_clipboard_change_property(display, key.window, key.property, type, 32,
                                           UInt32(words.count), bytes.baseAddress) != 0
        }
    }
}
#endif
