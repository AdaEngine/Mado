struct IMESurroundingText {
    let text: String
    let selection: Range<Int>
    let utf16Selection: Range<Int>

    init(_ text: String, selection: Range<Int>) throws {
        guard !text.utf8.contains(0),
              let lower = text.imeIndex(atUTF8Offset: selection.lowerBound),
              let upper = text.imeIndex(atUTF8Offset: selection.upperBound) else {
            throw MadoError.invalidIMESurroundingText
        }
        self.text = text
        self.selection = selection
        utf16Selection = lower.utf16Offset(in: text)..<upper.utf16Offset(in: text)
    }
}

extension String {
    func imeIndex(atUTF8Offset offset: Int) -> Index? {
        guard offset >= 0, let index = utf8.index(utf8.startIndex, offsetBy: offset, limitedBy: utf8.endIndex),
              index.samePosition(in: unicodeScalars) != nil else { return nil }
        return index
    }

    func imeUTF8Offset(fromUTF16 offset: Int) -> Int? {
        guard offset >= 0, let index = utf16.index(utf16.startIndex, offsetBy: offset, limitedBy: utf16.endIndex),
              let utf8Index = index.samePosition(in: utf8) else { return nil }
        return utf8.distance(from: utf8.startIndex, to: utf8Index)
    }
}
