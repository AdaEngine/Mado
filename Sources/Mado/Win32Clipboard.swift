#if os(Windows)
import Foundation
import WinSDK

final class Win32Clipboard {
    private let owner: HWND

    init(className: String, module: HINSTANCE) throws(MadoError) {
        // A message-only window can own the clipboard without appearing on screen.
        let messageOnlyParent = HWND(bitPattern: UInt(bitPattern: -3))
        let handle = withWideString(className) { name in
            CreateWindowExW(0, name, nil, 0, 0, 0, 0, 0, messageOnlyParent, nil, module, nil)
        }
        guard let handle else { throw win32Error("CreateWindowExW") }
        owner = handle
    }

    func close() { DestroyWindow(owner) }

    func setText(_ text: String) throws {
        try setItems([.text(text)])
    }

    func setItems(_ items: [WindowsTransferItem]) throws {
        var storage: [(format: UINT, handle: HGLOBAL)] = []
        var transferred = 0
        defer { for item in storage.dropFirst(transferred) { GlobalFree(item.handle) } }
        var formats = Set<UINT>()
        for item in items {
            guard item.format.index == -1, item.oleStorage == .memory else {
                throw MadoError.operationUnavailable("Indexed or streaming data requires OLE drag-and-drop")
            }
            let format = try item.format.native()
            guard formats.insert(format).inserted else { throw MadoError.operationUnavailable("Duplicate clipboard format") }
            storage.append((format, try win32GlobalStorage(item.data)))
        }

        guard OpenClipboard(owner) else { throw win32Error("OpenClipboard") }
        defer { CloseClipboard() }
        guard EmptyClipboard() else { throw win32Error("EmptyClipboard") }
        for item in storage {
            guard SetClipboardData(item.format, item.handle) != nil else { throw win32Error("SetClipboardData") }
            transferred += 1
        }
    }

    func formats() throws -> [WindowsTransferFormat] {
        guard OpenClipboard(owner) else { throw win32Error("OpenClipboard") }
        defer { CloseClipboard() }
        var result: [WindowsTransferFormat] = []
        var native: UINT = 0
        repeat {
            SetLastError(0)
            native = EnumClipboardFormats(native)
            if let format = WindowsTransferFormat(native: native) { result.append(format) }
        } while native != 0
        if GetLastError() != 0 { throw win32Error("EnumClipboardFormats") }
        return result
    }

    func item(_ format: WindowsTransferFormat) throws -> Data? {
        guard format.index == -1 else { throw MadoError.operationUnavailable("Indexed clipboard data") }
        let native = try format.native()
        guard OpenClipboard(owner) else { throw win32Error("OpenClipboard") }
        defer { CloseClipboard() }
        guard IsClipboardFormatAvailable(native) else { return nil }
        guard let data = GetClipboardData(native) else { throw win32Error("GetClipboardData") }
        return try win32GlobalData(data)
    }

    func text() throws(MadoError) -> String? {
        guard OpenClipboard(owner) else { throw win32Error("OpenClipboard") }
        defer { CloseClipboard() }
        guard IsClipboardFormatAvailable(UINT(CF_UNICODETEXT)) else { return nil }
        guard let data = GetClipboardData(UINT(CF_UNICODETEXT)) else { throw win32Error("GetClipboardData") }
        let count = Int(clamping: GlobalSize(data)) / MemoryLayout<WCHAR>.size
        guard count > 0 else { return nil }
        guard let bytes = GlobalLock(data) else { throw win32Error("GlobalLock") }
        defer { GlobalUnlock(data) }
        let units = UnsafeBufferPointer(start: bytes.assumingMemoryBound(to: WCHAR.self),
                                        count: min(count, clipboardByteLimit + 1))
        let content = units.prefix { $0 != 0 }
        guard content.count <= clipboardByteLimit else { throw .clipboardTextTooLarge }
        let text = String(decoding: content, as: UTF16.self)
        guard text.utf8.count <= clipboardByteLimit else { throw .clipboardTextTooLarge }
        return text
    }
}
#endif
