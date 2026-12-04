#if os(Linux)
import CWayland

private let evdevCodes: [UInt32: String] = {
    var codes: [UInt32: String] = [
        1: "Escape", 12: "Minus", 13: "Equal", 14: "Backspace", 15: "Tab",
        26: "BracketLeft", 27: "BracketRight", 28: "Enter", 29: "ControlLeft",
        39: "Semicolon", 40: "Quote", 41: "Backquote", 42: "ShiftLeft", 43: "Backslash",
        51: "Comma", 52: "Period", 53: "Slash", 54: "ShiftRight", 55: "NumpadMultiply",
        56: "AltLeft", 57: "Space", 58: "CapsLock", 69: "NumLock", 70: "ScrollLock",
        71: "Numpad7", 72: "Numpad8", 73: "Numpad9", 74: "NumpadSubtract",
        75: "Numpad4", 76: "Numpad5", 77: "Numpad6", 78: "NumpadAdd",
        79: "Numpad1", 80: "Numpad2", 81: "Numpad3", 82: "Numpad0", 83: "NumpadDecimal",
        86: "IntlBackslash", 87: "F11", 88: "F12", 89: "IntlRo", 90: "KanaMode", 91: "Lang5",
        92: "Convert", 93: "KanaMode", 94: "NonConvert", 95: "NumpadComma", 96: "NumpadEnter",
        97: "ControlRight", 98: "NumpadDivide", 99: "PrintScreen", 100: "AltRight",
        102: "Home", 103: "ArrowUp", 104: "PageUp", 105: "ArrowLeft", 106: "ArrowRight",
        107: "End", 108: "ArrowDown", 109: "PageDown", 110: "Insert", 111: "Delete",
        113: "AudioVolumeMute", 114: "AudioVolumeDown", 115: "AudioVolumeUp", 116: "Power",
        117: "NumpadEqual", 119: "Pause", 121: "NumpadComma", 122: "Lang1", 123: "Lang2",
        124: "IntlYen", 125: "MetaLeft", 126: "MetaRight", 127: "ContextMenu",
        142: "Sleep", 143: "WakeUp", 155: "LaunchMail", 158: "BrowserBack", 159: "BrowserForward",
        163: "MediaTrackNext", 164: "MediaPlayPause", 165: "MediaTrackPrevious", 166: "MediaStop",
        172: "BrowserHome", 173: "BrowserRefresh", 217: "BrowserSearch", 226: "MediaSelect",
    ]
    for (offset, digit) in "1234567890".enumerated() { codes[2 + UInt32(offset)] = "Digit\(digit)" }
    for (start, row) in [(16, "QWERTYUIOP"), (30, "ASDFGHJKL"), (44, "ZXCVBNM")] {
        for (offset, letter) in row.enumerated() { codes[UInt32(start + offset)] = "Key\(letter)" }
    }
    for number in 1...10 { codes[UInt32(58 + number)] = "F\(number)" }
    for number in 13...24 { codes[UInt32(170 + number)] = "F\(number)" }
    return codes
}()

private let keyNames: [String: String] = [
    "Return": "Enter", "KP_Enter": "Enter", "ISO_Left_Tab": "Tab", "KP_Tab": "Tab",
    "BackSpace": "Backspace", "Prior": "PageUp", "Next": "PageDown",
    "Left": "ArrowLeft", "Right": "ArrowRight", "Up": "ArrowUp", "Down": "ArrowDown",
    "KP_Left": "ArrowLeft", "KP_Right": "ArrowRight", "KP_Up": "ArrowUp", "KP_Down": "ArrowDown",
    "KP_Prior": "PageUp", "KP_Next": "PageDown", "KP_Home": "Home", "KP_End": "End",
    "KP_Insert": "Insert", "KP_Delete": "Delete", "KP_Begin": "Clear",
    "Shift_L": "Shift", "Shift_R": "Shift", "Control_L": "Control", "Control_R": "Control",
    "Alt_L": "Alt", "Alt_R": "Alt", "ISO_Level3_Shift": "AltGraph", "Mode_switch": "AltGraph",
    "Super_L": "Meta", "Super_R": "Meta", "Meta_L": "Meta", "Meta_R": "Meta",
    "Caps_Lock": "CapsLock", "Num_Lock": "NumLock", "Scroll_Lock": "ScrollLock",
    "Menu": "ContextMenu", "Print": "PrintScreen", "Multi_key": "Compose",
    "XF86AudioMute": "AudioVolumeMute", "XF86AudioLowerVolume": "AudioVolumeDown",
    "XF86AudioRaiseVolume": "AudioVolumeUp", "XF86AudioPlay": "MediaPlayPause",
    "XF86AudioStop": "MediaStop", "XF86AudioNext": "MediaTrackNext", "XF86AudioPrev": "MediaTrackPrevious",
    "XF86Back": "BrowserBack", "XF86Forward": "BrowserForward", "XF86HomePage": "BrowserHome",
    "XF86Refresh": "BrowserRefresh", "XF86Search": "BrowserSearch", "XF86Mail": "LaunchMail",
]

func linuxLogicalKey(_ symbol: UInt32) -> LogicalKey {
    if let scalar = Unicode.Scalar(xkb_keysym_to_utf32(symbol)), scalar.value != 0,
       scalar.properties.generalCategory != .control { return .character(String(scalar)) }
    var buffer = [CChar](repeating: 0, count: 128)
    let length = xkb_keysym_get_name(symbol, &buffer, buffer.count)
    guard length > 0 else { return .unidentified(symbol) }
    let name = String(decoding: buffer.prefix(Int(length)).map { UInt8(bitPattern: $0) }, as: UTF8.self)
    if name.hasPrefix("dead_") { return .dead(nil) }
    if name == "NoSymbol" || name.hasPrefix("0x") || name == "VoidSymbol" { return .unidentified(symbol) }
    return .named(keyNames[name] ?? name)
}

func linuxUpdateModifierKeys(_ keys: inout ModifierKeys, code: UInt32, pressed: Bool) -> Bool {
    let modifier: ModifierKeys = switch code {
    case 42: .leftShift
    case 54: .rightShift
    case 29: .leftControl
    case 97: .rightControl
    case 56: .leftAlt
    case 100: .rightAlt
    case 125: .leftSystem
    case 126: .rightSystem
    default: []
    }
    let previous = keys
    if pressed { keys.formUnion(modifier) }
    else { keys.subtract(modifier) }
    return previous != keys
}

func linuxKeyEvent(symbol: UInt32, base: UInt32?, scanCode: UInt32, evdev: UInt32, pressed: Bool,
                   repeated: Bool, modifiers: Modifiers, modifierKeys: ModifierKeys,
                   text: String?, allText: String?, synthetic: Bool = false) -> KeyEvent {
    let code = evdevCodes[evdev]
    let location: KeyLocation
    if code?.hasPrefix("Numpad") == true { location = .numpad }
    else if [29, 42, 56, 125].contains(evdev) { location = .left }
    else if [54, 97, 100, 126].contains(evdev) { location = .right }
    else { location = .standard }
    return KeyEvent(nativeKeyCode: symbol, scanCode: scanCode, state: pressed ? .pressed : .released,
                    isRepeat: repeated, modifiers: modifiers, code: code, location: location,
                    logicalKey: linuxLogicalKey(symbol), keyWithoutModifiers: base.map(linuxLogicalKey),
                    text: text, textWithAllModifiers: allText, modifierKeys: modifierKeys, isSynthetic: synthetic)
}

func linuxKeyText(_ text: String?) -> String? {
    guard var text else { return nil }
    text.unicodeScalars.removeAll { $0.properties.generalCategory == .control }
    return text.isEmpty ? nil : text
}
#endif
