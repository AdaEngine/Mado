#if os(Linux)
import Foundation

public struct LinuxTransferItem: Equatable, Sendable {
    public let mimeType: String
    public let data: Data

    public init(mimeType: String, data: Data) {
        self.mimeType = mimeType
        self.data = data
    }

    public static func files(_ urls: [URL]) -> Self {
        let paths = urls.filter(\.isFileURL).map(\.absoluteString)
        return Self(mimeType: "text/uri-list", data: Data(paths.map { $0 + "\r\n" }.joined().utf8))
    }
}

/// Data supplied on the event-loop thread only when a consumer requests a format.
public struct LinuxDragPayload {
    public let mimeTypes: [String]
    private let read: (String) -> Data?

    public init(mimeTypes: [String], data: @escaping (String) -> Data?) throws {
        guard !mimeTypes.isEmpty, Set(mimeTypes).count == mimeTypes.count else {
            throw MadoError.operationUnavailable("A drag needs a unique list of transfer formats")
        }
        for mime in mimeTypes { try validateLinuxTransferFormat(mime) }
        self.mimeTypes = mimeTypes
        read = data
    }

    init(items: [String: Data]) {
        mimeTypes = items.keys.sorted()
        read = { items[$0] }
    }

    func data(for mime: String) -> Data? {
        guard mimeTypes.contains(mime), let data = read(mime), data.count <= clipboardByteLimit else { return nil }
        return data
    }
}

public struct LinuxDragIcon: Equatable, Sendable {
    public let image: WindowImage
    /// Position of the image's top left relative to the pointer, in pixels.
    public let offset: PhysicalPosition

    public init(image: WindowImage, offset: PhysicalPosition = PhysicalPosition(x: 0, y: 0)) {
        self.image = image
        self.offset = offset
    }
}

public enum LinuxDragAction: Equatable, Sendable { case copy, move, link, ask }

public struct LinuxDragActions: OptionSet, Sendable {
    public let rawValue: UInt8
    public init(rawValue: UInt8) { self.rawValue = rawValue }
    public static let copy = Self(rawValue: 1)
    public static let move = Self(rawValue: 2)
    public static let link = Self(rawValue: 4)
    public static let ask = Self(rawValue: 8)

    public init(_ action: LinuxDragAction) {
        switch action {
        case .copy: self = .copy
        case .move: self = .move
        case .link: self = .link
        case .ask: self = .ask
        }
    }

    func containsAction(_ action: LinuxDragAction) -> Bool { contains(Self(action)) }
    var preferred: LinuxDragAction? { [.copy, .move, .link, .ask].first(where: containsAction) }
}

public enum LinuxSelection: Sendable { case clipboard, primary }

public struct LinuxDragUpdate: Equatable, Sendable {
    public let id: UUID
    public let position: PhysicalPosition
    public let mimeTypes: [String]
    public let offeredActions: LinuxDragActions
    public let action: LinuxDragAction?
    /// True when a Wayland source requests an explicit choice at drop time.
    public let isChoosingAction: Bool

    init(id: UUID, position: PhysicalPosition, mimeTypes: [String], offeredActions: LinuxDragActions = [],
         action: LinuxDragAction? = nil, isChoosingAction: Bool = false) {
        self.id = id
        self.position = position
        self.mimeTypes = mimeTypes
        self.offeredActions = offeredActions
        self.action = action
        self.isChoosingAction = isChoosingAction
    }
}

public struct LinuxDropDecision: Equatable, Sendable {
    /// Ordered formats to receive when the source drops its data.
    public let mimeTypes: [String]
    public let actions: LinuxDragActions
    public let preferredAction: LinuxDragAction?

    public init(mimeTypes: [String], actions: LinuxDragActions = .copy, preferredAction: LinuxDragAction? = nil) {
        self.mimeTypes = mimeTypes
        self.actions = actions
        self.preferredAction = preferredAction
    }

    func filtered(to formats: [String], supported actions: LinuxDragActions) -> LinuxDropDecision? {
        let valid = self.actions.intersection(actions)
        var offered = Set(formats)
        let types = mimeTypes.filter { offered.remove($0) != nil }
        guard !valid.isEmpty, !types.isEmpty else { return nil }
        let preferred = preferredAction.flatMap { valid.containsAction($0) ? $0 : nil } ?? valid.preferred
        return LinuxDropDecision(mimeTypes: types, actions: valid, preferredAction: preferred)
    }
}

public struct LinuxDrop: Equatable, Sendable {
    public let drag: LinuxDragUpdate
    public let items: [LinuxTransferItem]
    public var item: LinuxTransferItem { items[0] }
    public let action: LinuxDragAction
}

typealias LinuxDropHandler = (LinuxDragUpdate) -> LinuxDropDecision?
typealias LinuxTextReply = (Result<String?, MadoError>) -> Void
typealias LinuxDataReply = (Result<Data?, MadoError>) -> Void
typealias LinuxFormatsReply = (Result<[String], MadoError>) -> Void
typealias LinuxDragReply = (LinuxDragAction?) -> Void

// Native Linux backends are confined to the thread that owns their display connection.
protocol LinuxTransferBackend: AnyObject {
    var proxy: EventLoopProxy { get }
    func begin() throws
    func end()
    func wait(timeout: Duration?) throws
    func pumpEvents() -> Bool
    func takeWakeUp() -> Bool
    func availableMonitors() -> [Monitor]
    func listenToDevices(_ policy: DeviceEventPolicy, _ emit: @escaping (DeviceID, DeviceEvent) -> Void) throws
    func makeWindow(_ attributes: WindowAttributes, parent: (any LinuxWindowControls)?,
                    events: @escaping (WindowEvent) -> Void) throws -> any LinuxWindowControls & NativeWindow
    func setClipboardText(_ text: String) throws
    func readClipboardText(_ reply: @escaping LinuxTextReply)
    func setSelectionItems(_ items: [String: Data], selection: LinuxSelection) throws
    func requestSelectionFormats(_ selection: LinuxSelection, _ reply: @escaping LinuxFormatsReply)
    func requestSelectionData(_ mimeType: String, selection: LinuxSelection, _ reply: @escaping LinuxDataReply)
    func startDrag(window: any LinuxWindowControls, payload: LinuxDragPayload, actions: LinuxDragActions,
                   preferred: LinuxDragAction, icon: LinuxDragIcon?, _ reply: @escaping LinuxDragReply) throws
    func requestDragData(_ id: UUID, mime: String, _ reply: @escaping LinuxDataReply)
    func resolveDragAction(_ id: UUID, action: LinuxDragAction?) throws
    func cancelDrag()
}

extension LinuxTransferBackend {
    func resolveDragAction(_ id: UUID, action: LinuxDragAction?) throws {
        throw MadoError.operationUnavailable("An explicit drag action choice is unavailable")
    }
}

func collectLinuxDrop(_ formats: [String], receive: @escaping (String, @escaping LinuxDataReply) -> Void,
                      complete: @escaping ([LinuxTransferItem]?) -> Void) {
    func fetch(_ remaining: ArraySlice<String>, _ items: [LinuxTransferItem]) {
        guard let mime = remaining.first else { complete(items.isEmpty ? nil : items); return }
        receive(mime) { result in
            guard case .success(let data?) = result else { complete(nil); return }
            fetch(remaining.dropFirst(), items + [LinuxTransferItem(mimeType: mime, data: data)])
        }
    }
    fetch(formats[...], [])
}

func makeLinuxBackend(_ choice: LinuxBackend) throws -> any LinuxTransferBackend & NativeEventLoop {
    switch choice {
    case .wayland: return try WaylandEventLoop()
    case .x11: return try X11EventLoop()
    case .automatic:
        if let display = ProcessInfo.processInfo.environment["DISPLAY"], !display.isEmpty { return try X11EventLoop() }
        if WaylandEventLoop.isAvailable { return try WaylandEventLoop() }
        return try X11EventLoop()
    }
}

extension LinuxTransferBackend where Self: NativeEventLoop {
    @MainActor func createWindow(_ attributes: WindowAttributes, events: @escaping (WindowEvent) -> Void) throws -> any NativeWindow {
        try makeWindow(attributes, parent: nil, events: events)
    }

    @MainActor func requestClipboardText(_ reply: @escaping ClipboardReply) {
        readClipboardText { result in MainActor.assumeIsolated { reply(result) } }
    }
}

func linuxTransferItems(_ items: [LinuxTransferItem]) throws(MadoError) -> [String: Data] {
    guard !items.isEmpty else { throw .operationUnavailable("A payload without formats") }
    var result: [String: Data] = [:]
    for item in items {
        try validateLinuxTransferFormat(item.mimeType)
        guard result[item.mimeType] == nil else { throw .operationUnavailable("Repeated transfer format") }
        guard item.data.count <= clipboardByteLimit else { throw .clipboardTextTooLarge }
        result[item.mimeType] = item.data
    }
    return result
}

func validateLinuxTransferFormat(_ name: String) throws(MadoError) {
    guard !name.isEmpty, name.utf8.count <= 1024, !name.utf8.contains(0) else {
        throw .operationUnavailable("Invalid transfer format")
    }
}

let linuxTextFormats = ["text/plain;charset=utf-8", "UTF8_STRING", "text/plain", "STRING"]

func linuxClipboardTextItems(_ text: String) -> [String: Data] {
    let utf8 = Data(text.utf8)
    var result = Dictionary(uniqueKeysWithValues: linuxTextFormats.dropLast().map { ($0, utf8) })
    if text.unicodeScalars.allSatisfy({ $0.value <= 255 }) {
        result["STRING"] = Data(text.unicodeScalars.map { UInt8($0.value) })
    }
    return result
}

func linuxTransferText(_ data: Data, isLatin1: Bool = false) -> String {
    let bytes = data.prefix { $0 != 0 }
    if isLatin1 { return String(String.UnicodeScalarView(bytes.map(Unicode.Scalar.init))) }
    return String(decoding: bytes, as: UTF8.self)
}
#endif
