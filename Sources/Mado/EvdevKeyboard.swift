#if os(Linux) || os(Android)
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

func evdevKeyCode(_ code: UInt32) -> String? { evdevCodes[code] }
#endif
