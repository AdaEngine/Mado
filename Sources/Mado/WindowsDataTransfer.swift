#if os(Windows)
import CWindows
import Foundation
import WinSDK

public enum WindowsTransferFormat: Hashable, Sendable {
    case unicodeText, ansiText, files, bitmapDIB, bitmapDIBV5
    case registered(String)
    case fileContents(index: Int32)

    public static let html: Self = .registered("HTML Format")
    public static let png: Self = .registered("PNG")
    public static let fileDescriptors: Self = .registered("FileGroupDescriptorW")

    var index: Int32 {
        if case .fileContents(let index) = self { return index }
        return -1
    }

    init?(native: UINT) {
        switch native {
        case UINT(CF_UNICODETEXT): self = .unicodeText
        case UINT(CF_TEXT): self = .ansiText
        case UINT(CF_HDROP): self = .files
        case UINT(CF_DIB): self = .bitmapDIB
        case UINT(CF_DIBV5): self = .bitmapDIBV5
        case 0xC000...0xFFFF:
            var name = [WCHAR](repeating: 0, count: 256)
            let count = GetClipboardFormatNameW(native, &name, Int32(name.count))
            guard count > 0 else { return nil }
            self = .registered(String(decoding: name.prefix(Int(count)), as: UTF16.self))
        default: return nil
        }
    }

    func native() throws(MadoError) -> UINT {
        switch self {
        case .unicodeText: return UINT(CF_UNICODETEXT)
        case .ansiText: return UINT(CF_TEXT)
        case .files: return UINT(CF_HDROP)
        case .bitmapDIB: return UINT(CF_DIB)
        case .bitmapDIBV5: return UINT(CF_DIBV5)
        case .fileContents(let index):
            guard index >= 0 else { throw MadoError.operationUnavailable("Invalid virtual file index") }
            return try WindowsTransferFormat.registered("FileContents").native()
        case .registered(let name):
            guard !name.isEmpty, !name.utf16.contains(0) else {
                throw MadoError.operationUnavailable("Invalid registered clipboard format name")
            }
            let format = withWideString(name) { RegisterClipboardFormatW($0) }
            guard format != 0 else { throw win32Error("RegisterClipboardFormatW") }
            return format
        }
    }
}

public enum WindowsOLEStorage: Equatable, Sendable { case memory, stream }

public struct WindowsVirtualFile: Equatable, Sendable {
    public let name: String
    public let data: Data
    public init(name: String, data: Data) { self.name = name; self.data = data }
}

public struct WindowsTransferItem: Equatable, Sendable {
    public let format: WindowsTransferFormat
    public let data: Data
    public let oleStorage: WindowsOLEStorage

    public init(format: WindowsTransferFormat, data: Data, oleStorage: WindowsOLEStorage = .memory) {
        self.format = format
        self.data = data
        self.oleStorage = oleStorage
    }

    public static func text(_ text: String) throws -> WindowsTransferItem {
        guard !text.utf16.contains(0) else { throw MadoError.clipboardContainsNull }
        let units = Array(text.utf16) + [0]
        return WindowsTransferItem(format: .unicodeText, data: units.withUnsafeBytes { Data($0) })
    }

    public static func png(_ data: Data) -> WindowsTransferItem { WindowsTransferItem(format: .png, data: data) }

    public static func html(fragment: String) -> WindowsTransferItem {
        func header(_ start: Int, _ end: Int, _ first: Int, _ last: Int) -> String {
            String(format: "Version:1.0\r\nStartHTML:%010llu\r\nEndHTML:%010llu\r\nStartFragment:%010llu\r\nEndFragment:%010llu\r\n",
                   UInt64(start), UInt64(end), UInt64(first), UInt64(last))
        }
        let before = "<html><body><!--StartFragment-->"
        let after = "<!--EndFragment--></body></html>"
        let start = header(0, 0, 0, 0).utf8.count
        let first = start + before.utf8.count
        let last = first + fragment.utf8.count
        let end = last + after.utf8.count
        let document = header(start, end, first, last) + before + fragment + after
        return WindowsTransferItem(format: .html, data: Data(document.utf8) + Data([0]))
    }

    public var htmlFragment: String? {
        guard format == .html else { return nil }
        let header = String(decoding: data.prefix(512), as: UTF8.self)
        func offset(_ label: String) -> Int? {
            guard let line = header.split(whereSeparator: \.isNewline).first(where: { $0.hasPrefix(label) }) else { return nil }
            return Int(line.dropFirst(label.count))
        }
        guard let first = offset("StartFragment:"), let last = offset("EndFragment:"),
              first >= 0, last >= first, last <= data.count else { return nil }
        return String(data: data.dropFirst(first).prefix(last - first), encoding: .utf8)
    }

    /// Builds a shell descriptor plus one indexed IStream payload per virtual file.
    public static func virtualFiles(_ files: [WindowsVirtualFile]) throws -> [WindowsTransferItem] {
        guard !files.isEmpty, let count = UInt32(exactly: files.count), count <= UInt32(Int32.max) else {
            throw MadoError.operationUnavailable("Invalid virtual file count")
        }
        var descriptors = withUnsafeBytes(of: count) { Data($0) }
        var contents: [WindowsTransferItem] = []
        for (index, file) in files.enumerated() {
            let name = Array(file.name.utf16)
            guard !name.isEmpty, name.count < Int(MAX_PATH), !name.contains(0),
                  file.name != ".", file.name != "..", !file.name.contains(where: { "\\/:".contains($0) }) else {
                throw MadoError.operationUnavailable("Invalid virtual file name")
            }
            var descriptor = FILEDESCRIPTORW()
            descriptor.dwFlags = DWORD(FD_FILESIZE.rawValue)
            descriptor.nFileSizeHigh = UInt32(truncatingIfNeeded: UInt64(file.data.count) >> 32)
            descriptor.nFileSizeLow = UInt32(truncatingIfNeeded: file.data.count)
            withUnsafeMutableBytes(of: &descriptor.cFileName) { buffer in
                name.withUnsafeBytes { buffer.copyBytes(from: $0) }
            }
            withUnsafeBytes(of: &descriptor) { descriptors.append(contentsOf: $0) }
            contents.append(WindowsTransferItem(format: .fileContents(index: Int32(index)), data: file.data, oleStorage: .stream))
        }
        return [WindowsTransferItem(format: .fileDescriptors, data: descriptors)] + contents
    }

    public var virtualFileNames: [String]? {
        guard format == .fileDescriptors, let descriptors = win32FileDescriptors(data) else { return nil }
        return descriptors.map { descriptor in
            withUnsafeBytes(of: descriptor.cFileName) { units in
                String(decoding: units.bindMemory(to: WCHAR.self).prefix { $0 != 0 }, as: UTF16.self)
            }
        }
    }

    /// Builds a shell file list. Paths must be absolute paths on the local machine.
    public static func files(_ paths: [String]) throws -> WindowsTransferItem {
        guard !paths.isEmpty, paths.allSatisfy({ !$0.isEmpty && !$0.utf16.contains(0) }) else {
            throw MadoError.operationUnavailable("Invalid shell file list")
        }
        var header = DROPFILES()
        header.pFiles = DWORD(MemoryLayout<DROPFILES>.size)
        header.fWide = true
        var data = withUnsafeBytes(of: &header) { Data($0) }
        for path in paths {
            (Array(path.utf16) + [0]).withUnsafeBytes { data.append(contentsOf: $0) }
        }
        [UInt16(0)].withUnsafeBytes { data.append(contentsOf: $0) }
        return WindowsTransferItem(format: .files, data: data)
    }
}

private func win32FileDescriptors(_ data: Data) -> [FILEDESCRIPTORW]? {
    let start = MemoryLayout<UInt32>.size
    let size = MemoryLayout<FILEDESCRIPTORW>.stride
    guard data.count >= start else { return nil }
    return data.withUnsafeBytes { bytes in
        let count = Int(bytes.loadUnaligned(as: UInt32.self))
        guard count <= (data.count - start) / size else { return nil }
        return (0..<count).map { bytes.loadUnaligned(fromByteOffset: start + $0 * size, as: FILEDESCRIPTORW.self) }
    }
}

public struct WindowsDragActions: OptionSet, Sendable {
    public let rawValue: UInt32
    public init(rawValue: UInt32) { self.rawValue = rawValue }
    public static let copy = WindowsDragActions(rawValue: 1)
    public static let move = WindowsDragActions(rawValue: 2)
    public static let link = WindowsDragActions(rawValue: 4)
}

public struct WindowsDragUpdate: Equatable, Sendable {
    /// Remains stable from entry through the drop or exit.
    public let id: Foundation.UUID
    public let position: PhysicalPosition
    public let formats: [WindowsTransferFormat]
    public let allowedActions: WindowsDragActions
    public let proposedAction: WindowsDragActions
}

public struct WindowsDropResponse: Sendable {
    public let action: WindowsDragActions
    public let formats: [WindowsTransferFormat]
    public init(action: WindowsDragActions, formats: [WindowsTransferFormat]) {
        self.action = action
        self.formats = formats
    }
}

public struct WindowsDrop: Equatable, Sendable {
    public let offer: WindowsDragUpdate
    public let action: WindowsDragActions
    public let items: [WindowsTransferItem]
    public let filePaths: [String]
}

public enum WindowsDragResult: Equatable, Sendable {
    case dropped(WindowsDragActions)
    case canceled
}

public extension Window {
    /// The policy runs during the native drag loop. An accepted move requires a receiver
    /// that finishes the move synchronously before it returns true.
    func setWindowsDropPolicy(_ policy: (@MainActor (WindowsDragUpdate) -> WindowsDropResponse?)?,
                              receive: (@MainActor (WindowsDrop) -> Bool)? = nil) {
        let choose = policy.map { handler in { (offer: WindowsDragUpdate) in MainActor.assumeIsolated { handler(offer) } } }
        let accept = receive.map { handler in { (drop: WindowsDrop) in MainActor.assumeIsolated { handler(drop) } } }
        (native as? Win32Window)?.setDropPolicy(choose, receive: accept)
    }
}

func win32GlobalStorage(_ data: Data) throws(MadoError) -> HGLOBAL {
    guard let handle = GlobalAlloc(UINT(GMEM_MOVEABLE | GMEM_ZEROINIT), SIZE_T(max(1, data.count))) else {
        throw win32Error("GlobalAlloc")
    }
    guard let memory = GlobalLock(handle) else {
        let error = win32Error("GlobalLock")
        GlobalFree(handle)
        throw error
    }
    if !data.isEmpty { data.copyBytes(to: memory.assumingMemoryBound(to: UInt8.self), count: data.count) }
    GlobalUnlock(handle)
    return handle
}

func win32GlobalData(_ handle: HGLOBAL) throws(MadoError) -> Data {
    let length = Int(clamping: GlobalSize(handle))
    guard length > 0 else { return Data() }
    guard let memory = GlobalLock(handle) else { throw win32Error("GlobalLock") }
    defer { GlobalUnlock(handle) }
    return Data(bytes: memory, count: length)
}

func win32FilePaths(_ drop: HDROP) -> [String] {
    let count = DragQueryFileW(drop, UINT.max, nil, 0)
    return (0..<count).compactMap { index in
        let length = DragQueryFileW(drop, index, nil, 0)
        guard length > 0 else { return nil }
        var path = [WCHAR](repeating: 0, count: Int(length) + 1)
        let copied = DragQueryFileW(drop, index, &path, UINT(path.count))
        return copied > 0 ? String(decoding: path.prefix(Int(copied)), as: UTF16.self) : nil
    }
}

final class Win32DropTarget {
    private let window: HWND
    private let emit: (WindowEvent) -> Void
    private var offer: WindowsDragUpdate?
    private var registration: UnsafeMutableRawPointer?
    var policy: ((WindowsDragUpdate) -> WindowsDropResponse?)?
    var receiver: ((WindowsDrop) -> Bool)?

    init(window: HWND, emit: @escaping (WindowEvent) -> Void) {
        self.window = window
        self.emit = emit
    }

    func register() -> Bool {
        let context = Unmanaged.passUnretained(self).toOpaque()
        return mado_win32_register_drop(window, win32DropCallback, context, &registration) >= 0
    }

    func close() {
        if let registration {
            self.registration = nil
            mado_win32_close_drop(window, registration)
        }
        offer = nil
    }

    func handle(phase: Int32, source: UnsafeMutableRawPointer?, x: Int32, y: Int32, keys: DWORD, actions: DWORD) -> DWORD {
        guard registration != nil else { return 0 }
        if phase == 2 {
            if let offer { emit(.windowsDragLeft(offer.id)) }
            offer = nil
            return 0
        }
        let allowed = WindowsDragActions(rawValue: actions & 7)
        let proposed = proposedAction(keys: keys, allowed: allowed)
        var point = POINT(x: x, y: y)
        guard ScreenToClient(window, &point) else { return 0 }
        let formats = offer?.formats ?? source.map(dropFormats) ?? []
        let update = WindowsDragUpdate(id: offer?.id ?? Foundation.UUID(), position: PhysicalPosition(x: point.x, y: point.y),
                                       formats: formats, allowedActions: allowed, proposedAction: proposed)
        if phase == 0 { emit(.windowsDragEntered(update)) }
        if phase == 1 { emit(.windowsDragMoved(update)) }
        offer = phase == 3 ? nil : update
        let response: WindowsDropResponse?
        if let policy { response = policy(update) }
        else if formats.contains(.files) {
            response = WindowsDropResponse(action: .copy, formats: [.files])
        } else { response = nil }
        guard registration != nil, let response, allowed.contains(response.action), response.action.rawValue.nonzeroBitCount == 1,
              !response.formats.isEmpty, response.action != .move || receiver != nil else {
            if phase == 3 { emit(.windowsDragLeft(update.id)) }
            return 0
        }
        guard phase == 3 else { return response.action.rawValue }
        guard let source else { emit(.windowsDragLeft(update.id)); return 0 }
        var filePaths: [String] = []
        var readFormats = Set<WindowsTransferFormat>()
        let items = response.formats.compactMap { format -> WindowsTransferItem? in
            guard formats.contains(format), readFormats.insert(format).inserted,
                  let id = try? format.native() else { return nil }
            guard let result = readDrop(source, format: format, id: id) else { return nil }
            if format == .files { filePaths = result.files }
            return result.item
        }
        guard !items.isEmpty else { emit(.windowsDragLeft(update.id)); return 0 }
        let drop = WindowsDrop(offer: update, action: response.action, items: items, filePaths: filePaths)
        guard receiver?(drop) != false, registration != nil else { emit(.windowsDragLeft(update.id)); return 0 }
        emit(.windowsDragDropped(drop))
        if !filePaths.isEmpty { emit(.filesDropped(filePaths)) }
        return response.action.rawValue
    }

    private func dropFormats(_ source: UnsafeMutableRawPointer) -> [WindowsTransferFormat] {
        let count = mado_win32_drop_formats(source, nil, 0)
        var formats = [MadoDropFormat](repeating: MadoDropFormat(), count: Int(count))
        _ = mado_win32_drop_formats(source, &formats, count)
        var unique = Set<WindowsTransferFormat>()
        var available: [WindowsTransferFormat] = []
        for format in formats {
            guard let named = WindowsTransferFormat(native: format.format) else { continue }
            if named == .registered("FileContents") {
                if format.index >= 0, unique.insert(.fileContents(index: format.index)).inserted {
                    available.append(.fileContents(index: format.index))
                }
            } else if format.index == -1, unique.insert(named).inserted { available.append(named) }
        }
        if let descriptor = try? WindowsTransferFormat.fileDescriptors.native(), available.contains(.fileDescriptors),
           let names = readDrop(source, format: .fileDescriptors, id: descriptor)?.item.virtualFileNames {
            for index in names.indices {
                let format = WindowsTransferFormat.fileContents(index: Int32(index))
                if unique.insert(format).inserted { available.append(format) }
            }
        }
        return available
    }

    private func proposedAction(keys: DWORD, allowed: WindowsDragActions) -> WindowsDragActions {
        let control = keys & DWORD(MK_CONTROL) != 0
        let shift = keys & DWORD(MK_SHIFT) != 0
        let preferred: WindowsDragActions = control && shift ? .link : (shift ? .move : .copy)
        return allowed.contains(preferred) ? preferred : [.copy, .move, .link].first { allowed.contains($0) } ?? []
    }
}

private final class Win32DropRead {
    let format: WindowsTransferFormat
    var data: Data?
    var files: [String] = []
    var stream = false
    init(format: WindowsTransferFormat) { self.format = format }
}

private func readDrop(_ source: UnsafeMutableRawPointer, format: WindowsTransferFormat, id: UINT)
    -> (item: WindowsTransferItem, files: [String])? {
    let result = Win32DropRead(format: format)
    let status = mado_win32_read_drop(source, id, format.index, win32ReadDrop, win32ReadDropChunk,
                                     Unmanaged.passUnretained(result).toOpaque())
    guard status >= 0, let data = result.data else { return nil }
    return (WindowsTransferItem(format: format, data: data, oleStorage: result.stream ? .stream : .memory), result.files)
}

private let win32ReadDropChunk: MadoDropChunk = { context, bytes, length in
    guard let context, let bytes else { return }
    let result = Unmanaged<Win32DropRead>.fromOpaque(context).takeUnretainedValue()
    result.stream = true
    if result.data == nil { result.data = Data() }
    result.data?.append(bytes, count: Int(length))
}

private let win32ReadDrop: MadoDropRead = { context, handle in
    guard let context, let handle else { return }
    let result = Unmanaged<Win32DropRead>.fromOpaque(context).takeUnretainedValue()
    result.data = try? win32GlobalData(handle)
    if result.format == .files, let drop = HDROP(bitPattern: UInt(bitPattern: handle)) {
        result.files = win32FilePaths(drop)
    }
}

private let win32DropCallback: MadoDropCallback = { context, phase, data, x, y, keys, actions in
    guard let context else { return 0 }
    let target = Unmanaged<Win32DropTarget>.fromOpaque(context).takeUnretainedValue()
    return target.handle(phase: phase, source: data, x: x, y: y, keys: keys, actions: actions)
}

func win32StartDrag(_ items: [WindowsTransferItem], actions: WindowsDragActions) throws -> WindowsDragResult {
    guard !items.isEmpty, actions.rawValue & 7 != 0 else { throw MadoError.operationUnavailable("Empty Windows drag") }
    var native: [MadoTransferItem] = []
    defer { for item in native { GlobalFree(item.storage) } }
    var formats: [UINT: Set<Int32>] = [:]
    for item in items {
        let format = try item.format.native()
        guard formats[format, default: []].insert(item.format.index).inserted else {
            throw MadoError.operationUnavailable("Duplicate drag format")
        }
        let storage = try win32GlobalStorage(item.data)
        let medium: UINT = item.oleStorage == .stream ? 4 : 1
        native.append(MadoTransferItem(format: format, index: item.format.index, storage: storage,
                                       media: medium, length: UInt64(item.data.count)))
    }
    var performed: DWORD = 0
    let status = mado_win32_start_drag(native, UINT(clamping: native.count), actions.rawValue & 7, &performed)
    guard status >= 0 else { throw MadoError.systemCall("DoDragDrop", code: UInt32(bitPattern: status)) }
    return performed == 0 ? .canceled : .dropped(WindowsDragActions(rawValue: performed & 7))
}
#endif
