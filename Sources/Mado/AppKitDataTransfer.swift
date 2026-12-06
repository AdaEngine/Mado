#if os(macOS)
import AppKit

public enum AppKitDragAction: Equatable, Sendable {
    case copy, move, link, `private`

    var native: NSDragOperation {
        switch self {
        case .copy: .copy
        case .move: .move
        case .link: .link
        case .private: .private
        }
    }

    static let preference: [Self] = [.copy, .move, .link, .private]

    func isOffered(by operations: NSDragOperation) -> Bool {
        operations.contains(native) || (self == .copy && operations.contains(.generic))
    }

    func acceptedOperation(from operations: NSDragOperation) -> NSDragOperation {
        if operations.contains(native) { return native }
        if self == .copy && operations.contains(.generic) { return .generic }
        return []
    }
}

/// One pasteboard item with one or more alternative representations, keyed by pasteboard type.
public struct AppKitDragItem: Equatable, Sendable {
    public let representations: [String: Data]

    public init(representations: [String: Data]) { self.representations = representations }
    public static func text(_ text: String) -> Self {
        Self(representations: ["public.utf8-plain-text": Data(text.utf8)])
    }
    public static func file(_ url: URL) throws -> Self {
        guard url.isFileURL else { throw MadoError.operationUnavailable("An AppKit drag file must be a file URL") }
        return Self(representations: ["public.file-url": Data(url.absoluteString.utf8)])
    }
}

public struct AppKitDragUpdate: Equatable, Sendable {
    public let id: UUID
    public let position: PhysicalPosition
    public let formats: [String]
    public let actions: [AppKitDragAction]
    public let proposedAction: AppKitDragAction?
}

public struct AppKitDrop: Equatable, Sendable {
    public let update: AppKitDragUpdate
    public let items: [AppKitDragItem]
}

@MainActor
final class AppKitDragDestination {
    static let types: [NSPasteboard.PasteboardType] = [.fileURL, .string, .URL, .html, .rtf, .png, .tiff, .pdf]
    private var formats = AppKitDragDestination.types
    private var active: Incoming?
    private var mouseEvent: NSEvent?
    private var source: AppKitDragSource?
    private var lastUpdate: AppKitDragUpdate?

    private struct Incoming {
        let sequence: Int
        let id = UUID()
        var resolution: Resolution = .automatic
    }

    enum Resolution {
        case automatic, explicit(AppKitDragAction?)

        func action(from operations: NSDragOperation) -> AppKitDragAction? {
            switch self {
            case .automatic: AppKitDragAction.copy.isOffered(by: operations) ? .copy : nil
            case .explicit(let action): action.flatMap { $0.isOffered(by: operations) ? $0 : nil }
            }
        }
    }

    func reset() { active = nil; lastUpdate = nil; clearMouseEvent() }
    func recordMouseEvent(_ event: NSEvent) { mouseEvent = event }
    func clearMouseEvent() { mouseEvent = nil }

    func setAdditionalFormats(_ identifiers: [String], in view: NSView) {
        var types = Self.types
        for id in identifiers where !id.isEmpty && !id.utf8.contains(0) {
            let type = NSPasteboard.PasteboardType(id)
            if !types.contains(type) { types.append(type) }
        }
        formats = types
        view.registerForDraggedTypes(types)
    }

    func resolve(_ id: UUID, action: AppKitDragAction?) throws {
        guard active?.id == id else { throw MadoError.operationUnavailable("AppKit drag is no longer active") }
        active?.resolution = .explicit(action)
    }

    private func update(_ sender: any NSDraggingInfo, in view: NSView) -> AppKitDragUpdate? {
        guard let active, active.sequence == sender.draggingSequenceNumber else { return nil }
        let supported = Set(formats)
        let types = sender.draggingPasteboard.types?.filter { supported.contains($0) } ?? []
        let point = view.convertToBacking(view.convert(sender.draggingLocation, from: nil))
        let operations = sender.draggingSourceOperationMask
        return AppKitDragUpdate(id: active.id, position: AppKitEventLoop.position(x: point.x, y: point.y),
            formats: types.map(\.rawValue), actions: AppKitDragAction.preference.filter { $0.isOffered(by: operations) },
            proposedAction: types.isEmpty ? nil : active.resolution.action(from: operations))
    }

    func entered(_ sender: any NSDraggingInfo, in view: NSView, emit: ((WindowEvent) -> Void)?) -> NSDragOperation {
        if let active { emit?(.appKitDragLeft(active.id)) }
        active = Incoming(sequence: sender.draggingSequenceNumber)
        guard let update = update(sender, in: view), !update.formats.isEmpty else { active = nil; return [] }
        lastUpdate = update
        emit?(.appKitDragEntered(update))
        return update.proposedAction?.acceptedOperation(from: sender.draggingSourceOperationMask) ?? []
    }

    func updated(_ sender: any NSDraggingInfo, in view: NSView, emit: ((WindowEvent) -> Void)?) -> NSDragOperation {
        guard let update = update(sender, in: view) else { return [] }
        // AppKit may call periodically with an unchanged location; handler adaptation still
        // takes effect through the return value even when there is no new event to enqueue.
        if update != lastUpdate { emit?(.appKitDragMoved(update)); lastUpdate = update }
        return update.proposedAction?.acceptedOperation(from: sender.draggingSourceOperationMask) ?? []
    }

    func exited(_ sender: (any NSDraggingInfo)?, emit: ((WindowEvent) -> Void)?) {
        guard let active, sender == nil || sender?.draggingSequenceNumber == active.sequence else { return }
        self.active = nil
        lastUpdate = nil
        emit?(.appKitDragLeft(active.id))
    }

    func perform(_ sender: any NSDraggingInfo, in view: NSView, emit: ((WindowEvent) -> Void)?) -> Bool {
        guard let update = update(sender, in: view) else { return false }
        defer { active = nil; lastUpdate = nil }
        guard update.proposedAction != nil,
              let items = Self.snapshot(sender.draggingPasteboard, formats: formats), !items.isEmpty else {
            emit?(.appKitDragLeft(update.id))
            return false
        }
        emit?(.appKitDragDropped(AppKitDrop(update: update, items: items)))
        let paths = Self.filePaths(items)
        if !paths.isEmpty { emit?(.filesDropped(paths)) }
        return true
    }

    static func snapshot(_ board: NSPasteboard, formats: [NSPasteboard.PasteboardType], limit: Int = clipboardByteLimit) -> [AppKitDragItem]? {
        var remaining = limit
        let allowed = Set(formats)
        var result: [AppKitDragItem] = []
        for item in board.pasteboardItems ?? [] {
            var representations: [String: Data] = [:]
            for type in item.types where allowed.contains(type) {
                guard let data = item.data(forType: type) else { continue }
                guard data.count <= remaining else { return nil }
                remaining -= data.count
                representations[type.rawValue] = data
            }
            if !representations.isEmpty { result.append(AppKitDragItem(representations: representations)) }
        }
        return result
    }

    static func filePaths(_ items: [AppKitDragItem]) -> [String] {
        items.compactMap { item in
            guard let data = item.representations[NSPasteboard.PasteboardType.fileURL.rawValue],
                  let value = String(data: data, encoding: .utf8), let url = URL(string: value), url.isFileURL else { return nil }
            return url.path
        }
    }

    static func pasteboardItems(_ items: [AppKitDragItem]) throws -> [NSPasteboardItem] {
        guard !items.isEmpty else { throw MadoError.operationUnavailable("An AppKit drag requires data") }
        var remaining = clipboardByteLimit
        return try items.map { item in
            let writer = NSPasteboardItem()
            guard !item.representations.isEmpty else { throw MadoError.operationUnavailable("Empty AppKit pasteboard item") }
            for (identifier, data) in item.representations {
                guard data.count <= remaining else { throw MadoError.clipboardTextTooLarge }
                remaining -= data.count
                guard !identifier.isEmpty, !identifier.utf8.contains(0) else {
                    throw MadoError.operationUnavailable("Invalid AppKit pasteboard type")
                }
                let type = NSPasteboard.PasteboardType(identifier)
                let written: Bool
                if type == .string || type == .fileURL || type == .URL {
                    guard let text = String(data: data, encoding: .utf8) else {
                        throw MadoError.operationUnavailable("Invalid UTF-8 for an AppKit text pasteboard type")
                    }
                    written = writer.setString(text, forType: type)
                } else {
                    written = writer.setData(data, forType: type)
                }
                guard written else { throw MadoError.operationUnavailable("Cannot write AppKit pasteboard data") }
            }
            return writer
        }
    }

    func start(_ items: [AppKitDragItem], actions: [AppKitDragAction], image: NSImage?, in view: AppKitSurface) throws -> UUID {
        guard source == nil, let event = mouseEvent, let window = view.window, event.window === window,
              NSEvent.pressedMouseButtons & (1 << event.buttonNumber) != 0, !actions.isEmpty else {
            throw MadoError.operationUnavailable("Start an AppKit drag from a held mouse button with at least one action")
        }
        let writers = try Self.pasteboardItems(items)
        let point = view.convert(event.locationInWindow, from: nil)
        let preview = image ?? NSImage(systemSymbolName: "doc.on.doc", accessibilityDescription: nil)
        let size = preview?.size ?? NSSize(width: 24, height: 24)
        let draggingItems = writers.enumerated().map { index, writer in
            let item = NSDraggingItem(pasteboardWriter: writer)
            let offset = CGFloat(min(index, 4) * 3)
            item.setDraggingFrame(NSRect(x: point.x - size.width / 2 + offset,
                                         y: point.y - size.height / 2 + offset,
                                         width: size.width, height: size.height), contents: preview)
            return item
        }
        let source = AppKitDragSource(actions: actions) { [weak self, weak view] id, action in
            self?.source = nil
            view?.emit?(.appKitOutgoingDragFinished(id, action))
        }
        self.source = source
        clearMouseEvent()
        view.beginDraggingSession(with: draggingItems, event: event, source: source)
        return source.id
    }
}

@MainActor
private final class AppKitDragSource: NSObject, NSDraggingSource {
    let id = UUID()
    private let operations: NSDragOperation
    private let finish: (UUID, AppKitDragAction?) -> Void

    init(actions: [AppKitDragAction], finish: @escaping (UUID, AppKitDragAction?) -> Void) {
        operations = actions.reduce(into: NSDragOperation()) { $0.insert($1.native) }
        self.finish = finish
    }

    func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation { operations }
    func draggingSession(_ session: NSDraggingSession, endedAt point: NSPoint, operation: NSDragOperation) {
        finish(id, AppKitDragAction.preference.first { $0.isOffered(by: operation) })
    }
}

public extension Window {
    /// Enables additional pasteboard formats for drops, in addition to the standard types.
    func setAppKitDropFormats(_ identifiers: [String]) throws {
        let view = try appKitDragView()
        view.dragDestination.setAdditionalFormats(identifiers, in: view)
    }

    /// Selects an operation offered by the source, or rejects the current drag with `nil`.
    /// The new selection takes effect on the next AppKit drag update.
    func resolveAppKitDragAction(_ id: UUID, action: AppKitDragAction?) throws {
        try appKitDragView().dragDestination.resolve(id, action: action)
    }

    /// Begins a native drag from an event delivered while the mouse button remains held.
    /// Receives an `appKitOutgoingDragFinished` event with `nil` for cancellation.
    func startAppKitDrag(_ items: [AppKitDragItem], actions: [AppKitDragAction] = [.copy], image: NSImage? = nil) throws -> UUID {
        let view = try appKitDragView()
        return try view.dragDestination.start(items, actions: actions, image: image, in: view)
    }

    private func appKitDragView() throws -> AppKitSurface {
        guard let native = native as? AppKitWindow, native.alive else { throw MadoError.eventLoopInactive }
        return native.view
    }
}
#endif
