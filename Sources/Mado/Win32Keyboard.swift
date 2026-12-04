#if os(Windows)
import WinSDK

func win32KeyLocation(_ virtualKey: UInt32, scan: UInt32) -> KeyLocation {
    switch Int32(truncatingIfNeeded: virtualKey) {
    case VK_LWIN, VK_LMENU, VK_LCONTROL, VK_LSHIFT: return .left
    case VK_RWIN, VK_RMENU, VK_RCONTROL, VK_RSHIFT: return .right
    case VK_SHIFT: return scan & 0xFF == 0x36 ? .right : .left
    case VK_CONTROL, VK_MENU: return scan & 0x100 != 0 ? .right : .left
    case VK_NUMPAD0...VK_DIVIDE, VK_NUMLOCK: return .numpad
    case VK_RETURN where scan & 0x100 != 0: return .numpad
    case VK_INSERT, VK_DELETE, VK_HOME, VK_END, VK_PRIOR, VK_NEXT, VK_LEFT, VK_UP, VK_RIGHT, VK_DOWN, VK_CLEAR:
        return scan & 0x100 == 0 ? .numpad : .standard
    default: return .standard
    }
}

private func win32NamedKey(_ virtualKey: UInt32) -> String? {
    let key = Int32(truncatingIfNeeded: virtualKey)
    switch key {
    case VK_F1...VK_F24: return "F\(key - VK_F1 + 1)"
    case VK_RETURN: return "Enter"
    case VK_TAB: return "Tab"
    case VK_BACK: return "Backspace"
    case VK_ESCAPE: return "Escape"
    case VK_INSERT: return "Insert"
    case VK_DELETE: return "Delete"
    case VK_HOME: return "Home"
    case VK_END: return "End"
    case VK_PRIOR: return "PageUp"
    case VK_NEXT: return "PageDown"
    case VK_LEFT: return "ArrowLeft"
    case VK_RIGHT: return "ArrowRight"
    case VK_UP: return "ArrowUp"
    case VK_DOWN: return "ArrowDown"
    case VK_SHIFT, VK_LSHIFT, VK_RSHIFT: return "Shift"
    case VK_CONTROL, VK_LCONTROL, VK_RCONTROL: return "Control"
    case VK_MENU, VK_LMENU, VK_RMENU: return "Alt"
    case VK_LWIN, VK_RWIN: return "Meta"
    case VK_CAPITAL: return "CapsLock"
    case VK_NUMLOCK: return "NumLock"
    case VK_SCROLL: return "ScrollLock"
    case VK_APPS: return "ContextMenu"
    case VK_PAUSE: return "Pause"
    case VK_SNAPSHOT: return "PrintScreen"
    case VK_VOLUME_MUTE: return "AudioVolumeMute"
    case VK_VOLUME_DOWN: return "AudioVolumeDown"
    case VK_VOLUME_UP: return "AudioVolumeUp"
    case VK_MEDIA_NEXT_TRACK: return "MediaTrackNext"
    case VK_MEDIA_PREV_TRACK: return "MediaTrackPrevious"
    case VK_MEDIA_STOP: return "MediaStop"
    case VK_MEDIA_PLAY_PAUSE: return "MediaPlayPause"
    case VK_CLEAR: return "Clear"
    case VK_CANCEL: return "Cancel"
    case VK_SELECT: return "Select"
    case VK_EXECUTE: return "Execute"
    case VK_HELP: return "Help"
    case VK_BROWSER_BACK: return "BrowserBack"
    case VK_BROWSER_FORWARD: return "BrowserForward"
    case VK_BROWSER_REFRESH: return "BrowserRefresh"
    case VK_BROWSER_STOP: return "BrowserStop"
    case VK_BROWSER_SEARCH: return "BrowserSearch"
    case VK_BROWSER_FAVORITES: return "BrowserFavorites"
    case VK_BROWSER_HOME: return "BrowserHome"
    case VK_LAUNCH_MAIL: return "LaunchMail"
    case VK_LAUNCH_MEDIA_SELECT: return "LaunchMediaPlayer"
    case VK_LAUNCH_APP1: return "LaunchApplication1"
    case VK_LAUNCH_APP2: return "LaunchApplication2"
    case VK_SLEEP: return "Standby"
    case VK_CONVERT: return "Convert"
    case VK_NONCONVERT: return "NonConvert"
    case VK_MODECHANGE: return "ModeChange"
    case VK_FINAL: return "FinalMode"
    case VK_ACCEPT: return "Accept"
    case VK_PROCESSKEY: return "Process"
    default: return nil
    }
}

final class Win32Keyboard {
    private struct Translation {
        let text: String
        let isDead: Bool
    }

    private struct Layout {
        var plain: [UInt32: Translation] = [:]
        var hasAltGraph = false
    }

    private var layouts: [UInt: Layout] = [:]
    private var deadKeyPending = false
    private var syntheticAltGraphControl = false

    func warmCurrentLayout() { _ = layoutInfo(GetKeyboardLayout(0)) }
    func resetDeadKey() { deadKeyPending = false }

    func skipAltGraphCompanion(_ message: MSG) -> Bool {
        guard message.wParam == WPARAM(VK_CONTROL) || message.wParam == WPARAM(VK_LCONTROL),
              (message.lParam >> 16) & 0x1FF == 0x1D, layoutInfo(GetKeyboardLayout(0)).hasAltGraph else { return false }
        let isDown = message.message == UINT(WM_KEYDOWN) || message.message == UINT(WM_SYSKEYDOWN)
        let isUp = message.message == UINT(WM_KEYUP) || message.message == UINT(WM_SYSKEYUP)
        guard isDown || isUp else { return false }
        var next = MSG()
        guard PeekMessageW(&next, message.hwnd, UINT(WM_KEYFIRST), UINT(WM_KEYLAST), UINT(PM_NOREMOVE)),
              next.time == message.time, next.wParam == WPARAM(VK_MENU) || next.wParam == WPARAM(VK_RMENU),
              (next.lParam >> 16) & 0x1FF == 0x138 else { return false }
        let nextDown = next.message == UINT(WM_KEYDOWN) || next.message == UINT(WM_SYSKEYDOWN)
        let nextUp = next.message == UINT(WM_KEYUP) || next.message == UINT(WM_SYSKEYUP)
        guard (isDown && nextDown) || (isUp && nextUp) else { return false }
        syntheticAltGraphControl = isDown
        return true
    }

    func event(message: UINT, virtualKey: UInt32, lParam: LPARAM, modifiers: Modifiers) -> KeyEvent {
        let layout = GetKeyboardLayout(0)
        let scan = UInt32((lParam >> 16) & 0x1FF)
        var physicalScan = scan == 0 ? MapVirtualKeyExW(virtualKey, UINT(MAPVK_VK_TO_VSC_EX), layout)
            : ((scan & 0x100 != 0 ? 0xE000 : 0) | (scan & 0xFF))
        if virtualKey == UInt32(VK_NUMLOCK) { physicalScan = 0xE045 }
        if virtualKey == UInt32(VK_PAUSE) { physicalScan = 0x0045 }
        let code = win32PhysicalCodes[physicalScan]
        let locationScan = scan == 0 ? (physicalScan & 0xFF) | (physicalScan >= 0xE000 ? 0x100 : 0) : scan
        let pressed = message == UINT(WM_KEYDOWN) || message == UINT(WM_SYSKEYDOWN)
        var state = [BYTE](repeating: 0, count: 256)
        GetKeyboardState(&state)
        var sideKeys = win32ModifierKeys(state)
        var reportedModifiers = modifiers
        let layoutInfo = layoutInfo(layout)
        var logicalState = state
        let altKey = virtualKey == UInt32(VK_RMENU) || (virtualKey == UInt32(VK_MENU) && scan & 0x100 != 0)
        let altGraph = (sideKeys.contains(.rightAlt) || altKey) && layoutInfo.hasAltGraph
        if syntheticAltGraphControl && !sideKeys.contains(.rightAlt) && !altKey { syntheticAltGraphControl = false }
        if syntheticAltGraphControl {
            sideKeys.remove(.leftControl)
            if !sideKeys.contains(.rightControl) { reportedModifiers.remove(.control) }
        }
        if !altGraph {
            for key in [VK_CONTROL, VK_LCONTROL, VK_RCONTROL] { logicalState[Int(key)] = 0 }
        }
        let language = layout.map { UInt(bitPattern: $0) & 0x3FF }
        let named: String?
        if altKey && altGraph { named = "AltGraph" }
        else if virtualKey == UInt32(VK_KANA) { named = language == 0x12 ? "HangulMode" : "KanaMode" }
        else if virtualKey == UInt32(VK_HANJA) { named = language == 0x12 ? "HanjaMode" : "KanjiMode" }
        else { named = win32NamedKey(virtualKey) }
        let logicalText = translate(virtualKey, scan: physicalScan, state: logicalState, layout: layout)
        let unmodifiedText = layoutInfo.plain[virtualKey]
        let unmodified = named.map(LogicalKey.named)
            ?? unmodifiedText.map { .character($0.text) } ?? .unidentified(virtualKey)
        let logical: LogicalKey
        if let named { logical = .named(named) }
        else if let logicalText {
            if logicalText.isDead { logical = .dead(logicalText.text.isEmpty ? nil : logicalText.text) }
            else if deadKeyPending, logicalText.text.count > 1, let fallback = logicalText.text.last {
                logical = .character(String(fallback))
            } else { logical = .character(logicalText.text) }
        } else { logical = .unidentified(virtualKey) }
        let allText = pressed ? translate(virtualKey, scan: physicalScan, state: state, layout: layout) : nil
        if let allText, !allText.text.isEmpty || allText.isDead { deadKeyPending = allText.isDead }
        let fallbackText = pressed ? named.flatMap(win32NamedText) : nil
        let cookedText = pressed ? logicalText.flatMap { $0.isDead ? nil : $0.text } ?? fallbackText : nil
        let nativeText = allText.flatMap { $0.isDead ? nil : $0.text } ?? fallbackText
        return KeyEvent(nativeKeyCode: virtualKey, scanCode: scan,
                        state: pressed ? .pressed : .released, isRepeat: pressed && lParam & (1 << 30) != 0,
                        modifiers: reportedModifiers, code: code, location: win32KeyLocation(virtualKey, scan: locationScan),
                        physicalKey: code.map(PhysicalKey.code) ?? .unidentified(physicalScan), logicalKey: logical,
                        keyWithoutModifiers: unmodified, text: cookedText, textWithAllModifiers: nativeText,
                        modifierKeys: sideKeys)
    }

    private func translate(_ virtualKey: UInt32, scan: UInt32, state: [BYTE], layout: HKL?) -> Translation? {
        guard virtualKey > 0 && virtualKey < 0x100 else { return nil }
        var units = [WCHAR](repeating: 0, count: 8)
        // Flag 4 queries the layout without consuming or creating a dead key.
        let count = ToUnicodeEx(virtualKey, scan & 0xFF, state, &units, Int32(units.count), 4, layout)
        guard count != 0 else { return nil }
        let text = String(decoding: units.prefix(min(units.count, abs(Int(count)))), as: UTF16.self)
        return Translation(text: text, isDead: count < 0)
    }

    private func layoutInfo(_ layout: HKL?) -> Layout {
        guard let layout else { return Layout() }
        let id = UInt(bitPattern: layout)
        if let value = layouts[id] { return value }
        var value = Layout()
        let plain = [BYTE](repeating: 0, count: 256)
        var alternate = [BYTE](repeating: 0, count: 256)
        for key in [VK_CONTROL, VK_LCONTROL, VK_MENU, VK_RMENU] { alternate[Int(key)] = 0x80 }
        for key in 0x20..<0xFF {
            let virtualKey = UInt32(key)
            let scan = MapVirtualKeyExW(virtualKey, UINT(MAPVK_VK_TO_VSC), layout)
            guard scan != 0, win32NamedKey(virtualKey) == nil else { continue }
            value.plain[virtualKey] = translate(virtualKey, scan: scan, state: plain, layout: layout)
            if !value.hasAltGraph, let result = translate(virtualKey, scan: scan, state: alternate, layout: layout) {
                value.hasAltGraph = result.isDead || result.text.unicodeScalars.contains { $0.value > 32 && $0.value != 127 }
            }
        }
        layouts[id] = value
        return value
    }
}

func win32ModifierKeys(_ state: [BYTE]) -> ModifierKeys {
    let pairs: [(Int32, ModifierKeys)] = [
        (VK_LSHIFT, .leftShift), (VK_RSHIFT, .rightShift), (VK_LCONTROL, .leftControl), (VK_RCONTROL, .rightControl),
        (VK_LMENU, .leftAlt), (VK_RMENU, .rightAlt), (VK_LWIN, .leftSystem), (VK_RWIN, .rightSystem),
    ]
    return pairs.reduce(into: ModifierKeys()) { result, pair in
        if state[Int(pair.0)] & 0x80 != 0 { result.insert(pair.1) }
    }
}

private func win32NamedText(_ name: String) -> String? {
    switch name {
    case "Enter": "\r"
    case "Tab": "\t"
    case "Backspace": "\u{8}"
    case "Escape": "\u{1B}"
    default: nil
    }
}
#endif
