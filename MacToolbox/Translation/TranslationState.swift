import CoreGraphics
import Foundation

public enum ScreenshotTranslationMode: String, Codable, CaseIterable, Sendable {
    case inPlaceOverlay
    case splitCards

    public var title: String {
        switch self {
        case .inPlaceOverlay: "原图贴合"
        case .splitCards: "分块联动"
        }
    }
}

public struct TranslatedBlock: Equatable, Sendable {
    public let index: Int
    public let sourceText: String
    public let translatedText: String
    public let normalizedBox: CGRect
    public let lineCount: Int
    public let background: RGBAColor
    public let foreground: RGBAColor

    public init(index: Int, sourceText: String, translatedText: String, normalizedBox: CGRect,
                lineCount: Int = 1,
                background: RGBAColor = OCRTextBlock.defaultBackground,
                foreground: RGBAColor = OCRTextBlock.defaultForeground) {
        self.index = index
        self.sourceText = sourceText
        self.translatedText = translatedText
        self.normalizedBox = normalizedBox
        self.lineCount = max(1, lineCount)
        self.background = background
        self.foreground = foreground
    }

    public init(block: OCRTextBlock, translatedText: String) {
        self.init(
            index: block.index,
            sourceText: block.text,
            translatedText: translatedText,
            normalizedBox: block.normalizedBox,
            lineCount: block.lineCount,
            background: block.background,
            foreground: block.foreground
        )
    }
}

public enum StructuredTranslationParser {
    public static func formatPromptInput(blocks: [OCRTextBlock]) -> String {
        blocks.map { "[#\($0.index)]\n\($0.text)" }.joined(separator: "\n\n")
    }

    public static func resolve(blocks: [OCRTextBlock], responseText: String) -> (blocks: [TranslatedBlock], plainText: String) {
        let trimmed = responseText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !blocks.isEmpty else { return ([], responseText) }
        if blocks.count == 1 {
            let cleaned = stripSingleBlockPrefix(trimmed, expectedIndex: blocks[0].index)
            let finalText = cleaned.isEmpty ? trimmed : cleaned
            return ([TranslatedBlock(block: blocks[0], translatedText: finalText)], finalText)
        }

        let validIndices = Set(blocks.map(\.index))
        let parsed = parseNumberedBlocks(from: trimmed, validIndices: validIndices)
        if parsed.count >= max(2, (blocks.count + 1) / 2) {
            let resolved = blocks.map { block in
                let translated = parsed[block.index]?.trimmingCharacters(in: .whitespacesAndNewlines)
                let nonEmpty = (translated?.isEmpty == false) ? translated! : block.text
                return TranslatedBlock(block: block, translatedText: nonEmpty)
            }
            return (resolved, resolved.map(\.translatedText).joined(separator: "\n\n"))
        }

        let paragraphs = splitDoubleNewlineParagraphs(trimmed)
        if paragraphs.count == blocks.count {
            let resolved = zip(blocks, paragraphs).map { block, text in
                TranslatedBlock(block: block, translatedText: stripSingleBlockPrefix(text, expectedIndex: block.index))
            }
            return (resolved, resolved.map(\.translatedText).joined(separator: "\n\n"))
        }

        let singleLines = trimmed.components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        if singleLines.count == blocks.count {
            let resolved = zip(blocks, singleLines).map { block, text in
                TranslatedBlock(block: block, translatedText: stripSingleBlockPrefix(text, expectedIndex: block.index))
            }
            return (resolved, resolved.map(\.translatedText).joined(separator: "\n\n"))
        }

        return ([], trimmed.isEmpty ? responseText : trimmed)
    }

    private static func parseNumberedBlocks(from text: String, validIndices: Set<Int>) -> [Int: String] {
        var result: [Int: [String]] = [:]
        var currentIndex: Int?
        for rawLine in text.components(separatedBy: .newlines) {
            if let match = matchLeadingMarker(rawLine), validIndices.contains(match.index) {
                currentIndex = match.index
                if result[match.index] == nil { result[match.index] = [] }
                if !match.remainder.isEmpty {
                    result[match.index]?.append(match.remainder)
                }
            } else if let active = currentIndex {
                result[active, default: []].append(rawLine)
            }
        }
        var finalized: [Int: String] = [:]
        for (index, lines) in result {
            let joined = lines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
            if !joined.isEmpty { finalized[index] = joined }
        }
        return finalized
    }

    private static func matchLeadingMarker(_ line: String) -> (index: Int, remainder: String)? {
        var working = line.trimmingCharacters(in: .whitespaces)
        while working.hasPrefix("#") && !working.hasPrefix("#1") && !working.hasPrefix("#2")
            && !working.hasPrefix("#3") && !working.hasPrefix("#4") && !working.hasPrefix("#5")
            && !working.hasPrefix("#6") && !working.hasPrefix("#7") && !working.hasPrefix("#8")
            && !working.hasPrefix("#9") {
            working.removeFirst()
            working = working.trimmingCharacters(in: .whitespaces)
        }
        for (open, close) in [("[#", "]"), ("【#", "】"), ("[", "]"), ("【", "】")] {
            guard working.hasPrefix(open),
                  let closeRange = working.range(of: close) else { continue }
            let digits = working[working.index(working.startIndex, offsetBy: open.count)..<closeRange.lowerBound]
            guard !digits.isEmpty, digits.allSatisfy(\.isNumber), let number = Int(digits) else { continue }
            var rest = String(working[closeRange.upperBound...]).trimmingCharacters(in: .whitespaces)
            if rest.hasPrefix(":") || rest.hasPrefix("：") {
                rest.removeFirst()
                rest = rest.trimmingCharacters(in: .whitespaces)
            }
            return (number, rest)
        }
        return nil
    }

    private static func stripSingleBlockPrefix(_ text: String, expectedIndex: Int) -> String {
        let lines = text.components(separatedBy: .newlines)
        guard let first = lines.first, let match = matchLeadingMarker(first), match.index == expectedIndex else {
            return text.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let tail = ([match.remainder] + lines.dropFirst()).joined(separator: "\n")
        return tail.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func splitDoubleNewlineParagraphs(_ text: String) -> [String] {
        var paragraphs: [String] = []
        var current: [String] = []
        for line in text.components(separatedBy: .newlines) {
            if line.trimmingCharacters(in: .whitespaces).isEmpty {
                if !current.isEmpty {
                    paragraphs.append(current.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines))
                    current.removeAll()
                }
            } else {
                current.append(line)
            }
        }
        if !current.isEmpty {
            paragraphs.append(current.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines))
        }
        return paragraphs.filter { !$0.isEmpty }
    }
}

public enum TranslationOrigin: Equatable, Sendable {
    case clipboard(changeCount: Int)
    case selection(id: UUID)
    case screenshot(captureID: UUID, revision: UInt64)
    public var isScreenshot: Bool {
        if case .screenshot = self { return true }
        return false
    }
}

public struct TranslationSnapshot: Equatable, Sendable {
    public let id: UUID
    public let origin: TranslationOrigin
    public let text: String
    public let anchor: CGPoint
    public let blocks: [OCRTextBlock]
    public let selectionScreenRect: CGRect?

    public init(id: UUID, origin: TranslationOrigin, text: String, anchor: CGPoint,
                blocks: [OCRTextBlock] = [], selectionScreenRect: CGRect? = nil) {
        self.id = id
        self.origin = origin
        self.text = text
        self.anchor = anchor
        self.blocks = blocks
        self.selectionScreenRect = selectionScreenRect
    }
}

public struct OCRTicket: Equatable, Sendable {
    public let id: UUID
    public let captureID: UUID
    public let revision: UInt64
    public let anchor: CGPoint
    public let selectionScreenRect: CGRect?
    public var origin: TranslationOrigin { .screenshot(captureID: captureID, revision: revision) }

    public init(id: UUID, captureID: UUID, revision: UInt64, anchor: CGPoint, selectionScreenRect: CGRect? = nil) {
        self.id = id
        self.captureID = captureID
        self.revision = revision
        self.anchor = anchor
        self.selectionScreenRect = selectionScreenRect
    }
}

public struct TranslationTicket: Equatable, Sendable {
    public let id: UUID
    public let snapshot: TranslationSnapshot
    public let settingsRevision: UInt64
    public let target: TargetLanguage
}

/// Pure identity/state contract. The App coordinator starts work ONLY from returned tickets.
/// After each event it cancels tasks whose IDs no longer equal activeRequest/activeOCR.
public struct TranslationStateMachine: Sendable {
    public enum Failure: Equatable, Sendable {
        case text(TranslationSnapshot, TargetLanguage, TranslationError)
        case ocr(OCRTicket, TranslationError)
    }
    public enum Phase: Equatable, Sendable {
        case hidden
        case button(TranslationSnapshot)
        case extracting(OCRTicket)
        case loading(TranslationTicket)
        case ready(TranslationTicket, TranslationResponse)
        case failure(Failure)
    }
    public private(set) var phase: Phase = .hidden
    private var clipboardVersion: Int?
    private var offeredVersion: Int?
    private var candidateEligible = false
    public init() {}

    public var activeRequest: TranslationTicket? {
        if case .loading(let ticket) = phase { return ticket }
        return nil
    }
    public var activeOCR: OCRTicket? {
        if case .extracting(let ticket) = phase { return ticket }
        return nil
    }
    public var currentOrigin: TranslationOrigin? {
        switch phase {
        case .hidden: nil
        case .button(let snapshot): snapshot.origin
        case .extracting(let ticket): ticket.origin
        case .loading(let ticket), .ready(let ticket, _): ticket.snapshot.origin
        case .failure(.text(let snapshot, _, _)): snapshot.origin
        case .failure(.ocr(let ticket, _)): ticket.origin
        }
    }

    public mutating func externalVersionChanged(_ changeCount: Int, allowsCandidates: Bool = true) {
        guard clipboardVersion != changeCount else { return }
        clipboardVersion = changeCount
        offeredVersion = nil
        if case .selection? = currentOrigin { candidateEligible = false; return }
        candidateEligible = allowsCandidates && currentOrigin?.isScreenshot != true
        if case .clipboard? = currentOrigin { phase = .hidden }
        // Screenshot OCR/network is independent of later external copies.
    }

    @discardableResult
    public mutating func offerClipboardText(_ text: String, changeCount: Int, anchor: CGPoint,
                                            allowsCandidates: Bool) -> TranslationSnapshot? {
        guard candidateEligible, allowsCandidates, currentOrigin?.isScreenshot != true,
              clipboardVersion == changeCount, offeredVersion != changeCount,
              anchor.x.isFinite, anchor.y.isFinite,
              text.utf8.count <= AppLimits.textBytes,
              text.unicodeScalars.contains(where: { CharacterSet.letters.contains($0) }) else { return nil }
        let snapshot = TranslationSnapshot(id: UUID(), origin: .clipboard(changeCount: changeCount), text: text, anchor: anchor)
        offeredVersion = changeCount
        phase = .button(snapshot) // Deliberately no network ticket here.
        return snapshot
    }

    public mutating func click(snapshotID: UUID, settingsRevision: UInt64, target: TargetLanguage) -> TranslationTicket? {
        guard case .button(let snapshot) = phase, snapshot.id == snapshotID else { return nil }
        return start(snapshot: snapshot, settingsRevision: settingsRevision, target: target)
    }

    @discardableResult
    public mutating func offerSelectionText(_ text: String, anchor: CGPoint, allowsCandidates: Bool) -> TranslationSnapshot? {
        guard allowsCandidates, currentOrigin?.isScreenshot != true,
              anchor.x.isFinite, anchor.y.isFinite,
              text.utf8.count <= AppLimits.textBytes,
              text.unicodeScalars.contains(where: { CharacterSet.letters.contains($0) }) else { return nil }
        candidateEligible = false
        let id = UUID()
        let snapshot = TranslationSnapshot(id: id, origin: .selection(id: id), text: text, anchor: anchor)
        phase = .button(snapshot)
        return snapshot
    }

    public mutating func beginScreenshot(captureID: UUID, revision: UInt64, anchor: CGPoint,
                                         selectionScreenRect: CGRect? = nil) -> OCRTicket {
        candidateEligible = false
        let ticket = OCRTicket(id: UUID(), captureID: captureID, revision: revision,
                               anchor: anchor, selectionScreenRect: selectionScreenRect)
        phase = .extracting(ticket)
        return ticket
    }

    public mutating func completeOCR(_ ticket: OCRTicket, text: String, blocks: [OCRTextBlock] = [],
                                    settingsRevision: UInt64, target: TargetLanguage) -> TranslationTicket? {
        guard activeOCR == ticket else { return nil }
        let snapshot = TranslationSnapshot(id: UUID(), origin: ticket.origin, text: text, anchor: ticket.anchor,
                                           blocks: blocks, selectionScreenRect: ticket.selectionScreenRect)
        return start(snapshot: snapshot, settingsRevision: settingsRevision, target: target)
    }

    @discardableResult
    public mutating func failOCR(_ ticket: OCRTicket, error: TranslationError) -> Bool {
        guard activeOCR == ticket else { return false }
        phase = .failure(.ocr(ticket, error))
        return true
    }

    public mutating func retryOCR(id: UUID) -> OCRTicket? {
        guard case .failure(.ocr(let old, _)) = phase, old.id == id else { return nil }
        return beginScreenshot(captureID: old.captureID, revision: old.revision,
                               anchor: old.anchor, selectionScreenRect: old.selectionScreenRect)
    }

    @discardableResult
    public mutating func complete(_ ticket: TranslationTicket, response: TranslationResponse) -> Bool {
        guard activeRequest == ticket else { return false }
        phase = .ready(ticket, response)
        return true
    }

    @discardableResult
    public mutating func fail(_ ticket: TranslationTicket, error: TranslationError) -> Bool {
        guard activeRequest == ticket else { return false }
        phase = .failure(.text(ticket.snapshot, ticket.target, error))
        return true
    }

    public mutating func retry(snapshotID: UUID, settingsRevision: UInt64) -> TranslationTicket? {
        guard case .failure(.text(let snapshot, let target, _)) = phase, snapshot.id == snapshotID else { return nil }
        return start(snapshot: snapshot, settingsRevision: settingsRevision, target: target)
    }

    /// Changing the destination reuses the immutable source and invalidates the
    /// previous request, including a response that races with cancellation.
    public mutating func changeTarget(snapshotID: UUID, settingsRevision: UInt64,
                                      target: TargetLanguage) -> TranslationTicket? {
        let snapshot: TranslationSnapshot
        switch phase {
        case .button(let value): snapshot = value
        case .loading(let ticket), .ready(let ticket, _): snapshot = ticket.snapshot
        case .failure(.text(let value, _, _)): snapshot = value
        default: return nil
        }
        guard snapshot.id == snapshotID else { return nil }
        return start(snapshot: snapshot, settingsRevision: settingsRevision, target: target)
    }

    public mutating func expireButton(snapshotID: UUID) {
        if case .button(let snapshot) = phase, snapshot.id == snapshotID { close() }
    }

    public mutating func close() { phase = .hidden; candidateEligible = false }
    public mutating func settingsChanged() { close() }

    private mutating func start(snapshot: TranslationSnapshot, settingsRevision: UInt64,
                                target: TargetLanguage) -> TranslationTicket? {
        do { try ChatRequestBuilder.validateText(snapshot.text) }
        catch let error as TranslationError { phase = .failure(.text(snapshot, target, error)); return nil }
        catch { phase = .failure(.text(snapshot, target, .invalidResponse)); return nil }
        let ticket = TranslationTicket(id: UUID(), snapshot: snapshot, settingsRevision: settingsRevision, target: target)
        phase = .loading(ticket)
        return ticket
    }
}
