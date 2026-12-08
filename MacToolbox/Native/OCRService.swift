import CoreGraphics
import Foundation
import Vision

public struct OCRLineInput: Equatable, Sendable {
    public let text: String
    /// Normalized `[0, 1]` rectangle with origin `(0, 0)` at top-left.
    public let topLeftBox: CGRect

    public init(text: String, topLeftBox: CGRect) {
        self.text = text
        self.topLeftBox = topLeftBox
    }
}

public struct OCRTextBlock: Equatable, Sendable {
    public let index: Int
    public let text: String
    /// Normalized `[0, 1]` rectangle with origin `(0, 0)` at top-left.
    public let normalizedBox: CGRect
    public let lineCount: Int
    public let background: RGBAColor
    public let foreground: RGBAColor

    public static let defaultBackground = RGBAColor(red: 0.96, green: 0.96, blue: 0.97)
    public static let defaultForeground = RGBAColor(red: 0.10, green: 0.11, blue: 0.13)

    public init(index: Int, text: String, normalizedBox: CGRect, lineCount: Int = 1,
                background: RGBAColor = Self.defaultBackground,
                foreground: RGBAColor = Self.defaultForeground) {
        self.index = index
        self.text = text
        self.normalizedBox = normalizedBox
        self.lineCount = max(1, lineCount)
        self.background = background
        self.foreground = foreground
    }

    public static func contrastingForeground(for background: RGBAColor) -> RGBAColor {
        let luminance = 0.2126 * background.red + 0.7152 * background.green + 0.0722 * background.blue
        return luminance > 0.53
            ? RGBAColor(red: 0.09, green: 0.10, blue: 0.12)
            : RGBAColor(red: 0.96, green: 0.97, blue: 0.99)
    }
}

public enum OCRLayoutClusterer {
    private struct VisualLine {
        var text: String
        var box: CGRect
    }

    private struct BlockAccumulator {
        var lines: [VisualLine]
        var box: CGRect
        var totalLineHeight: CGFloat
        var avgHeight: CGFloat { totalLineHeight / CGFloat(max(1, lines.count)) }
        var firstLine: VisualLine { lines[0] }
        var lastLine: VisualLine { lines[lines.count - 1] }
    }

    public static func cluster(_ rawInputs: [OCRLineInput],
                               defaultBackground: RGBAColor = OCRTextBlock.defaultBackground,
                               defaultForeground: RGBAColor = OCRTextBlock.defaultForeground) -> [OCRTextBlock] {
        let unit = CGRect(x: 0, y: 0, width: 1, height: 1)
        let cleaned: [VisualLine] = rawInputs.compactMap { item in
            let trimmed = item.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty,
                  item.topLeftBox.origin.x.isFinite, item.topLeftBox.origin.y.isFinite,
                  item.topLeftBox.width.isFinite, item.topLeftBox.height.isFinite else { return nil }
            let clipped = item.topLeftBox.intersection(unit)
            guard !clipped.isNull, clipped.width > 0.0005, clipped.height > 0.0005 else { return nil }
            return VisualLine(text: trimmed, box: clipped)
        }
        guard !cleaned.isEmpty else { return [] }

        let mergedLines = mergeSameRowFragments(cleaned)
        let orderedLines = xySortLines(mergedLines)
        var accumulators: [BlockAccumulator] = []

        for line in orderedLines {
            if let matchIndex = bestMatchingBlockIndex(for: line, in: accumulators) {
                accumulators[matchIndex].lines.append(line)
                accumulators[matchIndex].box = accumulators[matchIndex].box.union(line.box)
                accumulators[matchIndex].totalLineHeight += line.box.height
            } else {
                accumulators.append(BlockAccumulator(lines: [line], box: line.box, totalLineHeight: line.box.height))
            }
        }

        let sortedBlocks = xySortBlocks(accumulators)
        return sortedBlocks.enumerated().map { offset, acc in
            let joined = acc.lines.dropFirst().reduce(acc.lines[0].text) { partial, next in
                joinWrappedLines(partial, next.text)
            }
            return OCRTextBlock(
                index: offset + 1,
                text: joined,
                normalizedBox: acc.box,
                lineCount: acc.lines.count,
                background: defaultBackground,
                foreground: defaultForeground
            )
        }
    }

    private static func mergeSameRowFragments(_ lines: [VisualLine]) -> [VisualLine] {
        let byRow = lines.sorted {
            abs($0.box.midY - $1.box.midY) <= min($0.box.height, $1.box.height) * 0.45
                ? $0.box.minX < $1.box.minX
                : $0.box.midY < $1.box.midY
        }
        var result: [VisualLine] = []
        for candidate in byRow {
            if let index = result.indices.reversed().first(where: { canMergeInline(result[$0], candidate) }) {
                let left: VisualLine
                let right: VisualLine
                if result[index].box.minX <= candidate.box.minX {
                    left = result[index]; right = candidate
                } else {
                    left = candidate; right = result[index]
                }
                result[index] = VisualLine(
                    text: joinInline(left.text, right.text),
                    box: left.box.union(right.box)
                )
            } else {
                result.append(candidate)
            }
        }
        return result
    }

    private static func canMergeInline(_ a: VisualLine, _ b: VisualLine) -> Bool {
        let minH = max(0.0005, min(a.box.height, b.box.height))
        let maxH = max(a.box.height, b.box.height)
        guard maxH / minH <= 1.45 else { return false }
        let overlapY = min(a.box.maxY, b.box.maxY) - max(a.box.minY, b.box.minY)
        guard overlapY / minH >= 0.55 else { return false }
        let left = a.box.minX <= b.box.minX ? a.box : b.box
        let right = a.box.minX <= b.box.minX ? b.box : a.box
        let gapX = right.minX - left.maxX
        return gapX >= -minH * 0.45 && gapX <= maxH * 1.12
    }

    private static func bestMatchingBlockIndex(for line: VisualLine, in blocks: [BlockAccumulator]) -> Int? {
        guard !startsNewListItem(line.text) else { return nil }
        var best: (index: Int, gapY: CGFloat)?
        for (index, block) in blocks.enumerated().reversed() {
            guard canAppendToParagraph(line, into: block) else { continue }
            let gapY = abs(line.box.minY - block.lastLine.box.maxY)
            if best == nil || gapY < best!.gapY {
                best = (index, gapY)
            }
        }
        return best?.index
    }

    private static func canAppendToParagraph(_ line: VisualLine, into block: BlockAccumulator) -> Bool {
        let h = max(0.0005, (block.avgHeight + line.box.height) * 0.5)
        let minH = max(0.0005, min(block.avgHeight, line.box.height))
        let maxH = max(block.avgHeight, line.box.height)
        guard maxH / minH <= 1.36 else { return false }

        let gapY = line.box.minY - block.lastLine.box.maxY
        guard gapY >= -0.35 * h, gapY <= 0.85 * h else { return false }

        let overlapX = min(block.box.maxX, line.box.maxX) - max(block.box.minX, line.box.minX)
        guard overlapX > min(block.box.width, line.box.width) * 0.25 else { return false }

        let leftDiffFirst = abs(line.box.minX - block.firstLine.box.minX)
        let leftDiffLast = abs(line.box.minX - block.lastLine.box.minX)
        let isIndentedFirstLine = block.lines.count == 1
            && block.firstLine.box.minX > line.box.minX
            && (block.firstLine.box.minX - line.box.minX) <= 2.6 * h
            && abs(line.box.maxX - block.firstLine.box.maxX) <= 2.0 * h
        guard min(leftDiffFirst, leftDiffLast) <= 1.85 * h || isIndentedFirstLine else { return false }

        if block.lines.count == 1 {
            // Keep short standalone headings separate from a much wider body line below.
            if !isIndentedFirstLine && line.box.width > block.firstLine.box.width * 1.45 {
                return false
            }
            if endsWithTerminalHeadingStop(block.firstLine.text) && block.firstLine.box.width < line.box.width * 0.78 {
                return false
            }
        } else {
            // If the previous line ended well short of the paragraph's right edge, the paragraph ended.
            if block.lastLine.box.maxX < block.box.maxX - max(block.box.width * 0.34, 2.5 * h) {
                return false
            }
            if line.box.maxX > block.box.maxX + 2.8 * h {
                return false
            }
        }
        return true
    }

    private static func xySortLines(_ lines: [VisualLine]) -> [VisualLine] {
        xyCut(lines, boxOf: \.box)
    }

    private static func xySortBlocks(_ blocks: [BlockAccumulator]) -> [BlockAccumulator] {
        xyCut(blocks, boxOf: \.box)
    }

    private static func xyCut<T>(_ items: [T], boxOf: (T) -> CGRect) -> [T] {
        guard items.count > 1 else { return items }

        let byY = items.sorted {
            let a = boxOf($0), b = boxOf($1)
            return a.minY == b.minY ? a.minX < b.minX : a.minY < b.minY
        }
        var prefixMaxY = boxOf(byY[0]).maxY
        for split in 1..<byY.count {
            let nextMinY = boxOf(byY[split]).minY
            if prefixMaxY <= nextMinY + 0.0005 {
                return xyCut(Array(byY[..<split]), boxOf: boxOf) + xyCut(Array(byY[split...]), boxOf: boxOf)
            }
            prefixMaxY = max(prefixMaxY, boxOf(byY[split]).maxY)
        }

        let byX = items.sorted {
            let a = boxOf($0), b = boxOf($1)
            return a.minX == b.minX ? a.minY < b.minY : a.minX < b.minX
        }
        var prefixMaxX = boxOf(byX[0]).maxX
        for split in 1..<byX.count {
            let nextMinX = boxOf(byX[split]).minX
            if prefixMaxX <= nextMinX - 0.002 {
                return xyCut(Array(byX[..<split]), boxOf: boxOf) + xyCut(Array(byX[split...]), boxOf: boxOf)
            }
            prefixMaxX = max(prefixMaxX, boxOf(byX[split]).maxX)
        }

        return byY
    }

    private static func startsNewListItem(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        for prefix in ["•", "·", "- ", "* ", "– ", "— ", "▪", "▸"] {
            if trimmed.hasPrefix(prefix) { return true }
        }
        if let first = trimmed.unicodeScalars.first, (0x2460...0x2473).contains(first.value) {
            return true
        }
        let scalars = Array(trimmed.unicodeScalars)
        if scalars.first == "(" || scalars.first == "（" {
            var idx = 1
            while idx < scalars.count, CharacterSet.decimalDigits.contains(scalars[idx]) { idx += 1 }
            if idx > 1, idx < scalars.count, scalars[idx] == ")" || scalars[idx] == "）" { return true }
        }
        var digits = 0
        while digits < scalars.count, digits < 4, CharacterSet.decimalDigits.contains(scalars[digits]) { digits += 1 }
        if digits > 0, digits + 1 < scalars.count,
           scalars[digits] == "." || scalars[digits] == ")" || scalars[digits] == "、",
           scalars[digits + 1] == " " || scalars[digits] == "、" {
            return true
        }
        return false
    }

    private static func endsWithTerminalHeadingStop(_ text: String) -> Bool {
        guard let last = text.last else { return false }
        return [":", "："].contains(last)
    }

    static func joinInline(_ left: String, _ right: String) -> String {
        guard let l = left.unicodeScalars.last, let r = right.unicodeScalars.first else { return left + right }
        if isCJKOrFullwidth(l) || isCJKOrFullwidth(r) { return left + right }
        return left + " " + right
    }

    static func joinWrappedLines(_ upper: String, _ lower: String) -> String {
        guard !upper.isEmpty, !lower.isEmpty else { return upper + lower }
        if upper.hasSuffix("-"), upper.count >= 2 {
            let beforeHyphen = upper[upper.index(upper.endIndex, offsetBy: -2)]
            if let firstLower = lower.first,
               beforeHyphen.isASCII && beforeHyphen.isLetter && firstLower.isASCII && firstLower.isLowercase {
                return String(upper.dropLast()) + lower
            }
        }
        guard let l = upper.unicodeScalars.last, let r = lower.unicodeScalars.first else { return upper + " " + lower }
        if isCJKOrFullwidth(l) || isCJKOrFullwidth(r) {
            return upper + lower
        }
        return upper + " " + lower
    }

    private static func isCJKOrFullwidth(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x2E80...0x9FFF, 0xAC00...0xD7AF, 0xF900...0xFAFF, 0xFE30...0xFE4F, 0xFF00...0xFFEF, 0x20000...0x2FA1F:
            return true
        default:
            return false
        }
    }
}

public actor OCRService {
    public init() {}

    public func recognizeBlocks(png: Data) throws -> [OCRTextBlock] {
        guard png.count <= AppLimits.historyQueueBytes else { throw CoreError.contentTooLarge }
        try Task.checkCancellation()
        let image = try ImageCodec.decode(png)
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = true
        request.automaticallyDetectsLanguage = true
        let supported = try request.supportedRecognitionLanguages()
        request.recognitionLanguages = ["en-US", "zh-Hans", "zh-Hant", "ja-JP", "ko-KR"].filter(supported.contains)
        try VNImageRequestHandler(cgImage: image).perform([request])
        try Task.checkCancellation()

        let rawLines: [OCRLineInput] = (request.results ?? []).compactMap { observation in
            guard let candidate = observation.topCandidates(1).first else { return nil }
            let box = observation.boundingBox
            let topLeft = CGRect(x: box.minX, y: 1.0 - box.maxY, width: box.width, height: box.height)
            return OCRLineInput(text: candidate.string, topLeftBox: topLeft)
        }

        let clustered = OCRLayoutClusterer.cluster(rawLines)
        let combined = clustered.map(\.text).joined(separator: "\n\n")
        guard !combined.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw TranslationError.noText }
        try ChatRequestBuilder.validateText(combined)

        return Self.attachBackgroundPalettes(clustered, in: image)
    }

    public static func attachBackgroundPalettes(_ blocks: [OCRTextBlock], in image: CGImage) -> [OCRTextBlock] {
        let bitmap = try? ImageCodec.context(width: image.width, height: image.height)
        bitmap?.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        return blocks.map { block in
            guard let bitmap, let bytes = bitmap.data?.assumingMemoryBound(to: UInt8.self) else { return block }
            let bg = Self.samplePerimeterBackground(
                normalizedBox: block.normalizedBox,
                bytes: bytes,
                width: image.width,
                height: image.height,
                bytesPerRow: bitmap.bytesPerRow
            )
            let fg = OCRTextBlock.contrastingForeground(for: bg)
            return OCRTextBlock(
                index: block.index,
                text: block.text,
                normalizedBox: block.normalizedBox,
                lineCount: block.lineCount,
                background: bg,
                foreground: fg
            )
        }
    }

    public func recognize(png: Data) throws -> String {
        let blocks = try recognizeBlocks(png: png)
        return blocks.map(\.text).joined(separator: "\n\n")
    }

    private static func samplePerimeterBackground(normalizedBox: CGRect, bytes: UnsafePointer<UInt8>,
                                                  width: Int, height: Int, bytesPerRow: Int) -> RGBAColor {
        guard width > 0, height > 0 else { return OCRTextBlock.defaultBackground }
        let left = max(0, min(width - 1, Int((normalizedBox.minX * CGFloat(width)).rounded()) - 2))
        let right = max(0, min(width - 1, Int((normalizedBox.maxX * CGFloat(width)).rounded()) + 2))
        let top = max(0, min(height - 1, Int((normalizedBox.minY * CGFloat(height)).rounded()) - 2))
        let bottom = max(0, min(height - 1, Int((normalizedBox.maxY * CGFloat(height)).rounded()) + 2))

        var reds: [Double] = []
        var greens: [Double] = []
        var blues: [Double] = []
        reds.reserveCapacity(40); greens.reserveCapacity(40); blues.reserveCapacity(40)

        func addSample(x: Int, y: Int) {
            let offset = y * bytesPerRow + x * 4
            let alpha = Int(bytes[offset + 3])
            guard alpha > 0 else { return }
            let r = min(255, (Int(bytes[offset]) * 255 + alpha / 2) / alpha)
            let g = min(255, (Int(bytes[offset + 1]) * 255 + alpha / 2) / alpha)
            let b = min(255, (Int(bytes[offset + 2]) * 255 + alpha / 2) / alpha)
            reds.append(Double(r) / 255.0)
            greens.append(Double(g) / 255.0)
            blues.append(Double(b) / 255.0)
        }

        let steps = 10
        for i in 0...steps {
            let x = left + (right - left) * i / steps
            addSample(x: x, y: top)
            addSample(x: x, y: bottom)
        }
        for i in 1..<steps {
            let y = top + (bottom - top) * i / steps
            addSample(x: left, y: y)
            addSample(x: right, y: y)
        }

        guard !reds.isEmpty else { return OCRTextBlock.defaultBackground }
        reds.sort(); greens.sort(); blues.sort()
        let mid = reds.count / 2
        return RGBAColor(red: reds[mid], green: greens[mid], blue: blues[mid])
    }
}
