#if os(Linux)
import CWayland
import Foundation
import Glibc

final class WaylandDataTransfer {
    private struct Incoming {
        let reply: LinuxDataReply
        var bytes: [UInt8] = []
        var deadline: ContinuousClock.Instant
    }

    private struct Outgoing {
        let bytes: [UInt8]
        var index: Int = 0
        var deadline: ContinuousClock.Instant
    }

    private struct Offer {
        let isPrimary: Bool
        var types: Set<String> = []
        var action: UInt32 = 0
        var sourceActions: LinuxDragActions?
    }

    private struct Drag {
        let id = UUID()
        let offer: OpaquePointer
        let window: WaylandWindow
        let formats: [String]
        let serial: UInt32
        var decision: LinuxDropDecision?
        var position: PhysicalPosition
    }

    private struct DragSource {
        let source: OpaquePointer
        let surface: OpaquePointer
        let reply: LinuxDragReply
        let payload: LinuxDragPayload
        let icon: OpaquePointer?
        var action: LinuxDragAction?
    }

    private struct PendingChoice {
        let drag: Drag
        let decision: LinuxDropDecision
        let deadline: ContinuousClock.Instant
    }

    private static let copy = UInt32(WL_DATA_DEVICE_MANAGER_DND_ACTION_COPY.rawValue)
    private static let move = UInt32(WL_DATA_DEVICE_MANAGER_DND_ACTION_MOVE.rawValue)
    private static let ask = UInt32(WL_DATA_DEVICE_MANAGER_DND_ACTION_ASK.rawValue)
    private static let supportedActions: LinuxDragActions = [.copy, .move, .ask]
    private unowned let owner: WaylandEventLoop
    private let manager: OpaquePointer
    private let device: OpaquePointer
    private var inputSerial: UInt32?
    private var selection: OpaquePointer?
    private var primarySelection: OpaquePointer?
    private var primaryManager: OpaquePointer?
    private var primaryDevice: OpaquePointer?
    private var drag: Drag?
    private var pendingChoices: [UUID: PendingChoice] = [:]
    private var offers: [OpaquePointer: Offer] = [:]
    private var sources: [OpaquePointer: [String: Data]] = [:]
    private var currentSource: OpaquePointer?
    private var primarySource: OpaquePointer?
    private var dragSource: DragSource?
    private var incoming: [Int32: Incoming] = [:]
    private var outgoing: [Int32: Outgoing] = [:]
    private var completedDrops: [OpaquePointer: (WaylandWindow, LinuxDrop)] = [:]

    init?(owner: WaylandEventLoop, manager: OpaquePointer, seat: OpaquePointer) {
        guard let device = wl_data_device_manager_get_data_device(manager, seat) else { return nil }
        self.owner = owner
        self.manager = manager
        self.device = device
        wl_data_device_add_listener(device, dataDeviceListener, Unmanaged.passUnretained(self).toOpaque())
    }

    var pollDescriptors: [pollfd] {
        incoming.keys.map { pollfd(fd: $0, events: Int16(POLLIN), revents: 0) }
            + outgoing.keys.map { pollfd(fd: $0, events: Int16(POLLOUT), revents: 0) }
    }

    var timeUntilExpiration: Duration? {
        let deadline = (incoming.values.map(\.deadline) + outgoing.values.map(\.deadline) + pendingChoices.values.map(\.deadline)).min()
        return deadline.map { max(.zero, ContinuousClock.now.duration(to: $0)) }
    }

    func recordInput(_ serial: UInt32) { inputSerial = serial }

    func attachPrimary(_ manager: OpaquePointer, seat: OpaquePointer) {
        guard primaryDevice == nil, let device = zwp_primary_selection_device_manager_v1_get_device(manager, seat) else { return }
        primaryManager = manager
        primaryDevice = device
        zwp_primary_selection_device_v1_add_listener(device, primaryDeviceListener, Unmanaged.passUnretained(self).toOpaque())
    }

    private func createSource(formats: [String], items: [String: Data] = [:]) throws -> OpaquePointer {
        guard let source = wl_data_device_manager_create_data_source(manager) else {
            throw MadoError.operationUnavailable("Wayland data source")
        }
        wl_data_source_add_listener(source, dataSourceListener, Unmanaged.passUnretained(self).toOpaque())
        for mime in formats { wl_data_source_offer(source, mime) }
        sources[source] = items
        return source
    }

    func setText(_ text: String) throws { try setItems(linuxClipboardTextItems(text)) }

    func setItems(_ items: [String: Data], selection kind: LinuxSelection = .clipboard) throws {
        guard let inputSerial else { throw MadoError.operationUnavailable("Wayland clipboard write before user input") }
        if kind == .primary {
            guard let primaryManager, let primaryDevice,
                  let source = zwp_primary_selection_device_manager_v1_create_source(primaryManager) else {
                throw MadoError.operationUnavailable("Wayland primary selection")
            }
            zwp_primary_selection_source_v1_add_listener(source, primarySourceListener, Unmanaged.passUnretained(self).toOpaque())
            for mime in items.keys.sorted() { zwp_primary_selection_source_v1_offer(source, mime) }
            if let primarySource { cancelPrimarySource(primarySource) }
            primarySource = source
            sources[source] = items
            zwp_primary_selection_device_v1_set_selection(primaryDevice, source, inputSerial)
            return
        }
        let source = try createSource(formats: items.keys.sorted(), items: items)
        if let currentSource { cancelSource(currentSource) }
        currentSource = source
        wl_data_device_set_selection(device, source, inputSerial)
    }

    func requestText(_ reply: @escaping LinuxTextReply) {
        let available = Set(formats(.clipboard))
        guard let mime = linuxTextFormats.first(where: available.contains) else {
            reply(.success(nil))
            return
        }
        requestData(mime) { result in
            reply(result.map { $0.map { linuxTransferText($0, isLatin1: mime == "STRING") } })
        }
    }

    func formats(_ kind: LinuxSelection) -> [String] {
        let source = kind == .clipboard ? currentSource : primarySource
        let selection = kind == .clipboard ? self.selection : primarySelection
        if let source, let items = sources[source] { return items.keys.sorted() }
        return selection.flatMap { offers[$0]?.types.sorted() } ?? []
    }

    func requestData(_ mime: String, selection kind: LinuxSelection = .clipboard, _ reply: @escaping LinuxDataReply) {
        let source = kind == .clipboard ? currentSource : primarySource
        let selection = kind == .clipboard ? self.selection : primarySelection
        if let source, let items = sources[source] { reply(.success(items[mime])); return }
        guard let selection, offers[selection]?.types.contains(mime) == true else { reply(.success(nil)); return }
        receive(selection, mime: mime, reply: reply)
    }

    func startDrag(surface: OpaquePointer, serial: UInt32, payload: LinuxDragPayload, actions: LinuxDragActions,
                   preferred: LinuxDragAction, icon: LinuxDragIcon?, reply: @escaping LinuxDragReply) throws {
        guard dragSource == nil, wl_proxy_get_version(device) >= 3 else {
            throw MadoError.operationUnavailable("Wayland drag requires data device v3 and an idle source")
        }
        guard actions.containsAction(preferred), actions.isSubset(of: Self.supportedActions),
              !actions.intersection([.copy, .move]).isEmpty else {
            throw MadoError.operationUnavailable("Wayland drag actions require copy or move")
        }
        let source = try createSource(formats: payload.mimeTypes)
        let dragIcon: (surface: OpaquePointer, buffer: OpaquePointer)?
        do {
            dragIcon = try icon.map(makeDragIcon)
        } catch {
            cancelSource(source)
            throw error
        }
        dragSource = DragSource(source: source, surface: surface, reply: reply, payload: payload, icon: dragIcon?.surface)
        wl_data_source_set_actions(source, Self.nativeActions(actions))
        wl_data_device_start_drag(device, source, surface, dragIcon?.surface, serial)
        if let dragIcon {
            wl_surface_commit(dragIcon.surface)
            wl_buffer_destroy(dragIcon.buffer)
        }
    }

    private func makeDragIcon(_ icon: LinuxDragIcon) throws -> (surface: OpaquePointer, buffer: OpaquePointer) {
        guard let compositor = owner.compositor, let shm = owner.sharedMemory,
              let buffer = mado_wl_rgba_buffer(shm, icon.image.rgba, icon.image.size.width, icon.image.size.height) else {
            throw MadoError.operationUnavailable("Wayland drag icon")
        }
        guard let surface = wl_compositor_create_surface(compositor) else {
            wl_buffer_destroy(buffer)
            throw MadoError.displayUnavailable
        }
        if wl_proxy_get_version(surface) >= 5 {
            wl_surface_attach(surface, buffer, 0, 0)
            wl_surface_offset(surface, icon.offset.x, icon.offset.y)
        } else {
            wl_surface_attach(surface, buffer, icon.offset.x, icon.offset.y)
        }
        wl_surface_damage(surface, icon.offset.x, icon.offset.y,
                          Int32(clamping: icon.image.size.width), Int32(clamping: icon.image.size.height))
        return (surface, buffer)
    }

    private func receive(_ offer: OpaquePointer, mime: String, reply: @escaping LinuxDataReply) {
        var pipe = [Int32](repeating: -1, count: 2)
        guard mado_wl_clip_pipe(&pipe) == 0 else { reply(.failure(x11Error("pipe2"))); return }
        incoming[pipe[0]] = Incoming(reply: reply, deadline: deadline())
        if offers[offer]?.isPrimary == true { zwp_primary_selection_offer_v1_receive(offer, mime, pipe[1]) }
        else { wl_data_offer_receive(offer, mime, pipe[1]) }
        Glibc.close(pipe[1])
    }

    func advanceTransfers() {
        let now = ContinuousClock.now
        for id in pendingChoices.filter({ $0.value.deadline <= now }).keys {
            if let choice = pendingChoices.removeValue(forKey: id) { reject(choice.drag) }
        }
        for fd in Array(incoming.keys) {
            guard var request = incoming.removeValue(forKey: fd) else { continue }
            if request.deadline <= now {
                Glibc.close(fd)
                request.reply(.failure(.clipboardRequestTimedOut))
                continue
            }
            let originalCount = request.bytes.count
            let bufferSize = min(64 * 1024, clipboardByteLimit - originalCount + 1)
            request.bytes.append(contentsOf: repeatElement(UInt8(0), count: bufferSize))
            let length = request.bytes.withUnsafeMutableBytes { bytes in
                Glibc.read(fd, bytes.baseAddress?.advanced(by: originalCount), bufferSize)
            }
            let failure = errno
            request.bytes.removeLast(bufferSize - max(length, 0))
            if request.bytes.count > clipboardByteLimit {
                Glibc.close(fd)
                request.reply(.failure(.clipboardTextTooLarge))
            } else if length == 0 {
                Glibc.close(fd)
                request.reply(.success(Data(request.bytes)))
            } else if length > 0 || failure == EAGAIN || failure == EINTR {
                if length > 0 { request.deadline = deadline() }
                incoming[fd] = request
            } else {
                Glibc.close(fd)
                request.reply(.failure(.systemCall("read", code: UInt32(bitPattern: failure))))
            }
        }

        for fd in Array(outgoing.keys) {
            guard var transfer = outgoing.removeValue(forKey: fd) else { continue }
            if transfer.deadline <= now || transfer.index == transfer.bytes.count { Glibc.close(fd); continue }
            let count = min(64 * 1024, transfer.bytes.count - transfer.index)
            let length = transfer.bytes.withUnsafeBytes { bytes in
                mado_wl_clip_write(fd, bytes.baseAddress?.advanced(by: transfer.index), count)
            }
            let failure = errno
            if length > 0 { transfer.index += length; transfer.deadline = deadline() }
            if transfer.index < transfer.bytes.count && (length > 0 || failure == EAGAIN || failure == EINTR) {
                outgoing[fd] = transfer
            } else { Glibc.close(fd) }
        }
    }

    func addOffer(_ offer: OpaquePointer) {
        offers[offer] = Offer(isPrimary: false)
        wl_data_offer_add_listener(offer, dataOfferListener, Unmanaged.passUnretained(self).toOpaque())
    }

    func addPrimaryOffer(_ offer: OpaquePointer) {
        offers[offer] = Offer(isPrimary: true)
        zwp_primary_selection_offer_v1_add_listener(offer, primaryOfferListener, Unmanaged.passUnretained(self).toOpaque())
    }

    var hasPrimary: Bool { primaryDevice != nil }

    func updatePrimarySelection(_ offer: OpaquePointer?) {
        if let primarySelection, primarySelection != offer { destroyOffer(primarySelection) }
        primarySelection = offer
    }

    func addMIME(_ mime: String, to offer: OpaquePointer) { offers[offer]?.types.insert(mime) }
    func setAction(_ action: UInt32, for offer: OpaquePointer) { offers[offer]?.action = action }

    func setOfferedActions(_ actions: UInt32, for offer: OpaquePointer) {
        offers[offer]?.sourceActions = Self.actions(actions)
        if drag?.offer == offer { updateDecision(emitMove: true) }
    }

    private static func nativeActions(_ actions: LinuxDragActions) -> UInt32 {
        (actions.contains(.copy) ? copy : 0) | (actions.contains(.move) ? move : 0) | (actions.contains(.ask) ? ask : 0)
    }

    private static func actions(_ mask: UInt32) -> LinuxDragActions {
        var actions: LinuxDragActions = []
        if mask & copy != 0 { actions.insert(.copy) }
        if mask & move != 0 { actions.insert(.move) }
        if mask & ask != 0 { actions.insert(.ask) }
        return actions
    }

    func updateSelection(_ offer: OpaquePointer?) {
        if let selection, selection != offer { destroyOffer(selection) }
        selection = offer
    }

    func enterDrag(_ offer: OpaquePointer?, on surface: OpaquePointer?, serial: UInt32, x: Int32, y: Int32) {
        leaveDrag()
        guard let offer else { return }
        guard let window = owner.window(surface) else {
            wl_data_offer_accept(offer, serial, nil)
            destroyOffer(offer)
            return
        }
        let types = offers[offer]?.types ?? []
        drag = Drag(offer: offer, window: window, formats: types.sorted(), serial: serial,
                    position: position(x, y, window: window))
        updateDecision(entering: true)
    }

    func leaveDrag() {
        guard let drag else { return }
        self.drag = nil
        destroyOffer(drag.offer)
        if drag.window.nativeHandle != nil { drag.window.emit(.linuxDragLeft(drag.id)) }
    }

    private func position(_ x: Int32, _ y: Int32, window: WaylandWindow) -> PhysicalPosition {
        PhysicalPosition(x: Int32(clamping: Int64((Double(x) / 256 * window.scaleFactor).rounded())),
                         y: Int32(clamping: Int64((Double(y) / 256 * window.scaleFactor).rounded())))
    }

    func moveDrag(x: Int32, y: Int32) {
        guard var drag else { return }
        drag.position = position(x, y, window: drag.window)
        self.drag = drag
        updateDecision(emitMove: true)
    }

    private func update(for drag: Drag, choosingAction: Bool = false) -> LinuxDragUpdate {
        let legacy = wl_proxy_get_version(drag.offer) < 3
        let offer = offers[drag.offer]
        return LinuxDragUpdate(id: drag.id, position: drag.position, mimeTypes: drag.formats,
                               offeredActions: legacy ? .copy : offer?.sourceActions ?? Self.supportedActions,
                               action: legacy ? .copy : Self.actions(offer?.action ?? 0).preferred,
                               isChoosingAction: choosingAction)
    }

    private func decision(for drag: Drag, update: LinuxDragUpdate) -> LinuxDropDecision? {
        if let handler = drag.window.linuxDropHandler {
            return handler(update)?.filtered(to: drag.formats, supported: update.offeredActions)
        }
        guard let format = drag.window.dropFormats.first(where: drag.formats.contains) else { return nil }
        return LinuxDropDecision(mimeTypes: [format], actions: LinuxDragActions(drag.window.dropAction))
            .filtered(to: drag.formats, supported: update.offeredActions)
    }

    private func updateDecision(entering: Bool = false, emitMove: Bool = false) {
        guard var drag else { return }
        let update = update(for: drag)
        let next = decision(for: drag, update: update)
        guard self.drag?.id == drag.id else { return }
        if entering || next != drag.decision {
            drag.decision = next
            self.drag = drag
            if wl_proxy_get_version(drag.offer) >= 3 {
                let mask = Self.nativeActions(next?.actions ?? [])
                let preferred = next?.preferredAction.map { Self.nativeActions(LinuxDragActions($0)) } ?? 0
                wl_data_offer_set_actions(drag.offer, mask, preferred)
            }
            wl_data_offer_accept(drag.offer, drag.serial, next?.mimeTypes.first)
        }
        if entering { drag.window.emit(.linuxDragEntered(update)) }
        else if emitMove { drag.window.emit(.linuxDragMoved(update)) }
    }

    func requestDragData(_ id: UUID, mime: String, _ reply: @escaping LinuxDataReply) {
        let offer = drag?.id == id ? drag : pendingChoices[id]?.drag
        guard let drag = offer else { reply(.success(nil)); return }
        guard drag.formats.contains(mime) else { reply(.success(nil)); return }
        receive(drag.offer, mime: mime, reply: reply)
    }

    func drop() {
        guard let drag else { return }
        self.drag = nil
        let update = update(for: drag)
        if update.action == .ask {
            chooseAction(for: drag)
            return
        }
        guard let decision = drag.decision, let action = update.action, action != .ask,
              decision.actions.containsAction(action), drag.window.nativeHandle != nil else {
            reject(drag)
            return
        }
        receiveDrop(drag, formats: decision.mimeTypes, action: action)
    }

    private func chooseAction(for drag: Drag) {
        let update = update(for: drag, choosingAction: true)
        guard let picked = decision(for: drag, update: update),
              let concrete = picked.filtered(to: drag.formats, supported: update.offeredActions.intersection([.copy, .move])),
              let chosen = concrete.preferredAction, drag.window.nativeHandle != nil else {
            reject(drag)
            return
        }
        if picked.preferredAction == .ask {
            pendingChoices[drag.id] = PendingChoice(drag: drag, decision: concrete, deadline: .now.advanced(by: .seconds(30)))
            let request = LinuxDragUpdate(id: drag.id, position: drag.position, mimeTypes: drag.formats,
                                          offeredActions: concrete.actions, action: .ask, isChoosingAction: true)
            drag.window.emit(.linuxDragActionRequested(request))
        } else {
            resolve(drag, formats: concrete.mimeTypes, action: chosen)
        }
    }

    func resolveDragAction(_ id: UUID, action: LinuxDragAction?) throws {
        guard let choice = pendingChoices[id] else { throw MadoError.operationUnavailable("No pending Wayland drag action choice") }
        if let action, !choice.decision.actions.containsAction(action) {
            throw MadoError.operationUnavailable("The drag action is not available for this offer")
        }
        pendingChoices.removeValue(forKey: id)
        if let action { resolve(choice.drag, formats: choice.decision.mimeTypes, action: action) }
        else { reject(choice.drag) }
    }

    private func resolve(_ drag: Drag, formats: [String], action: LinuxDragAction) {
        let mask = Self.nativeActions(LinuxDragActions(action))
        wl_data_offer_set_actions(drag.offer, mask, mask)
        receiveDrop(drag, formats: formats, action: action)
    }

    private func reject(_ drag: Drag) {
        destroyOffer(drag.offer)
        if drag.window.nativeHandle != nil { drag.window.emit(.linuxDragLeft(drag.id)) }
    }

    private func receiveDrop(_ drag: Drag, formats: [String], action: LinuxDragAction) {
        let version = wl_proxy_get_version(drag.offer)
        let offer = drag.offer
        let update = update(for: drag)
        let final = LinuxDragUpdate(id: update.id, position: update.position, mimeTypes: update.mimeTypes,
                                    offeredActions: update.offeredActions, action: action)
        collectLinuxDrop(formats, receive: { [weak self] mime, reply in
            guard let self, self.offers[offer] != nil else { reply(.success(nil)); return }
            self.receive(offer, mime: mime, reply: reply)
        }) { [weak self] items in
            guard let self else { return }
            guard let items else {
                self.reject(drag)
                return
            }
            if version >= 3 { wl_data_offer_finish(offer) }
            self.destroyOffer(offer)
            guard drag.window.nativeHandle != nil else { return }
            let drop = LinuxDrop(drag: final, items: items, action: action)
            if version >= 3, let display = self.owner.display, let callback = wl_display_sync(display) {
                // The application may exit from its drop handler. A sync confirms the compositor saw finish first.
                self.completedDrops[callback] = (drag.window, drop)
                wl_callback_add_listener(callback, dropSyncListener, Unmanaged.passUnretained(self).toOpaque())
            } else {
                self.emitDrop(drop, to: drag.window)
            }
        }
    }

    func confirmedDrop(_ callback: OpaquePointer) {
        guard let (window, drop) = completedDrops.removeValue(forKey: callback) else { return }
        wl_callback_destroy(callback)
        if window.nativeHandle != nil { emitDrop(drop, to: window) }
    }

    private func emitDrop(_ drop: LinuxDrop, to window: WaylandWindow) {
        window.emit(.linuxDragDropped(drop))
        if let files = drop.items.first(where: { $0.mimeType == "text/uri-list" }) {
            let paths = filePathsFromURIList(linuxTransferText(files.data))
            if !paths.isEmpty { window.emit(.filesDropped(paths)) }
        }
    }

    private func destroyOffer(_ offer: OpaquePointer) {
        guard let item = offers.removeValue(forKey: offer) else { return }
        if item.isPrimary { zwp_primary_selection_offer_v1_destroy(offer) }
        else { wl_data_offer_destroy(offer) }
    }

    func send(_ source: OpaquePointer, mime: String, fd: Int32) {
        let data = dragSource.flatMap { $0.source == source ? $0.payload.data(for: mime) : nil } ?? sources[source]?[mime]
        guard let data, sources[source] != nil, mado_wl_nonblocking(fd) == 0 else {
            Glibc.close(fd)
            return
        }
        outgoing[fd] = Outgoing(bytes: Array(data), deadline: deadline())
    }

    func cancelSource(_ source: OpaquePointer, finished: Bool = false) {
        if sources.removeValue(forKey: source) != nil { wl_data_source_destroy(source) }
        if currentSource == source { currentSource = nil }
        if let dragSource, dragSource.source == source {
            self.dragSource = nil
            if let icon = dragSource.icon { wl_surface_destroy(icon) }
            dragSource.reply(finished && dragSource.action != .ask ? dragSource.action : nil)
        }
    }

    func cancelDrag() {
        if let dragSource { cancelSource(dragSource.source) }
    }

    func setSourceAction(_ source: OpaquePointer, _ action: UInt32) {
        guard dragSource?.source == source else { return }
        dragSource?.action = Self.actions(action).preferred
    }

    func cancelPrimarySource(_ source: OpaquePointer) {
        guard primarySource == source else { return }
        primarySource = nil
        sources.removeValue(forKey: source)
        zwp_primary_selection_source_v1_destroy(source)
    }

    func detachPrimary() {
        if let primarySource { cancelPrimarySource(primarySource) }
        updatePrimarySelection(nil)
        for handle in Array(offers.keys) where offers[handle]?.isPrimary == true { destroyOffer(handle) }
        if let primaryDevice { zwp_primary_selection_device_v1_destroy(primaryDevice) }
        primaryDevice = nil
        primaryManager = nil
    }

    func forgetWindow(_ surface: OpaquePointer) {
        if drag?.window.surface == surface { leaveDrag() }
        for id in pendingChoices.filter({ $0.value.drag.window.surface == surface }).keys {
            if let choice = pendingChoices.removeValue(forKey: id) { destroyOffer(choice.drag.offer) }
        }
        if let dragSource, dragSource.surface == surface { cancelSource(dragSource.source) }
    }

    func close() {
        for fd in incoming.keys { Glibc.close(fd) }
        for fd in outgoing.keys { Glibc.close(fd) }
        incoming.removeAll()
        outgoing.removeAll()
        for callback in completedDrops.keys { wl_callback_destroy(callback) }
        completedDrops.removeAll()
        pendingChoices.removeAll()
        detachPrimary()
        for source in Array(sources.keys) { cancelSource(source) }
        for offer in Array(offers.keys) { destroyOffer(offer) }
        if wl_proxy_get_version(device) >= 2 { wl_data_device_release(device) } else { wl_data_device_destroy(device) }
    }

    private func deadline() -> ContinuousClock.Instant { .now.advanced(by: .seconds(5)) }
}

private func withDataTransfer(_ context: UnsafeMutableRawPointer?, _ action: (WaylandDataTransfer) -> Void) {
    guard let context else { return }
    let transfer = Unmanaged<WaylandDataTransfer>.fromOpaque(context).takeUnretainedValue()
    action(transfer)
}

nonisolated(unsafe) private let dropSyncListener = waylandListener(wl_callback_listener(
    done: { context, callback, _ in
        guard let callback else { return }
        let address = UInt(bitPattern: callback)
        withDataTransfer(context) { $0.confirmedDrop(OpaquePointer(bitPattern: address)!) }
    }
))

nonisolated(unsafe) private let dataDeviceListener = waylandListener(wl_data_device_listener(
    data_offer: { context, _, offer in
        guard let offer else { return }
        let address = UInt(bitPattern: offer)
        withDataTransfer(context) { $0.addOffer(OpaquePointer(bitPattern: address)!) }
    },
    enter: { context, _, serial, surface, x, y, offer in
        let address = offer.map { UInt(bitPattern: $0) } ?? 0
        let target = surface.map { UInt(bitPattern: $0) } ?? 0
        withDataTransfer(context) { $0.enterDrag(OpaquePointer(bitPattern: address), on: OpaquePointer(bitPattern: target),
                                                serial: serial, x: x, y: y) }
    },
    leave: { context, _ in withDataTransfer(context) { $0.leaveDrag() } },
    motion: { context, _, _, x, y in withDataTransfer(context) { $0.moveDrag(x: x, y: y) } },
    drop: { context, _ in withDataTransfer(context) { $0.drop() } },
    selection: { context, _, offer in
        let address = offer.map { UInt(bitPattern: $0) } ?? 0
        withDataTransfer(context) { $0.updateSelection(OpaquePointer(bitPattern: address)) }
    }
))

nonisolated(unsafe) private let dataOfferListener = {
    var callbacks = wl_data_offer_listener()
    callbacks.offer = { context, offer, mime in
        guard let offer, let mime else { return }
        let address = UInt(bitPattern: offer)
        let format = String(cString: mime)
        withDataTransfer(context) { $0.addMIME(format, to: OpaquePointer(bitPattern: address)!) }
    }
    callbacks.source_actions = { context, offer, actions in
        guard let offer else { return }
        withDataTransfer(context) { $0.setOfferedActions(actions, for: offer) }
    }
    callbacks.action = { context, offer, action in
        guard let offer else { return }
        let address = UInt(bitPattern: offer)
        withDataTransfer(context) { $0.setAction(action, for: OpaquePointer(bitPattern: address)!) }
    }
    return waylandListener(callbacks)
}()

nonisolated(unsafe) private let dataSourceListener = {
    var callbacks = wl_data_source_listener()
    callbacks.target = { _, _, _ in }
    callbacks.send = { context, source, mime, fd in
        guard let context, let source, let mime else { Glibc.close(fd); return }
        let address = UInt(bitPattern: source)
        let format = String(cString: mime)
        withDataTransfer(context) { $0.send(OpaquePointer(bitPattern: address)!, mime: format, fd: fd) }
    }
    callbacks.cancelled = { context, source in
        guard let source else { return }
        let address = UInt(bitPattern: source)
        withDataTransfer(context) { $0.cancelSource(OpaquePointer(bitPattern: address)!) }
    }
    callbacks.dnd_drop_performed = { _, _ in }
    callbacks.dnd_finished = { context, source in
        guard let source else { return }
        let address = UInt(bitPattern: source)
        withDataTransfer(context) { $0.cancelSource(OpaquePointer(bitPattern: address)!, finished: true) }
    }
    callbacks.action = { context, source, action in
        guard let source else { return }
        let address = UInt(bitPattern: source)
        withDataTransfer(context) { $0.setSourceAction(OpaquePointer(bitPattern: address)!, action) }
    }
    return waylandListener(callbacks)
}()

nonisolated(unsafe) private let primaryDeviceListener = waylandListener(zwp_primary_selection_device_v1_listener(
    data_offer: { context, _, offer in
        guard let offer else { return }
        let address = UInt(bitPattern: offer)
        withDataTransfer(context) { $0.addPrimaryOffer(OpaquePointer(bitPattern: address)!) }
    },
    selection: { context, _, offer in
        let address = offer.map { UInt(bitPattern: $0) } ?? 0
        withDataTransfer(context) { $0.updatePrimarySelection(OpaquePointer(bitPattern: address)) }
    }
))

nonisolated(unsafe) private let primaryOfferListener = waylandListener(zwp_primary_selection_offer_v1_listener(
    offer: { context, offer, mime in
        guard let offer, let mime else { return }
        let address = UInt(bitPattern: offer)
        let format = String(cString: mime)
        withDataTransfer(context) { $0.addMIME(format, to: OpaquePointer(bitPattern: address)!) }
    }
))

nonisolated(unsafe) private let primarySourceListener = waylandListener(zwp_primary_selection_source_v1_listener(
    send: { context, source, mime, fd in
        guard let context, let source, let mime else { Glibc.close(fd); return }
        let address = UInt(bitPattern: source)
        let format = String(cString: mime)
        withDataTransfer(context) { $0.send(OpaquePointer(bitPattern: address)!, mime: format, fd: fd) }
    },
    cancelled: { context, source in
        guard let source else { return }
        let address = UInt(bitPattern: source)
        withDataTransfer(context) { $0.cancelPrimarySource(OpaquePointer(bitPattern: address)!) }
    }
))
#endif
