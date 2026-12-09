import CoreGraphics
import Foundation
import Testing
@testable import MacToolboxCore

@Test func layoutClustererSeparatesColumnsAndButtonsWhileMergingParagraphLines() {
    let lines: [OCRLineInput] = [
        // Top toolbar buttons at same Y, separated horizontally
        OCRLineInput(text: "File", topLeftBox: CGRect(x: 0.05, y: 0.04, width: 0.06, height: 0.03)),
        OCRLineInput(text: "Export", topLeftBox: CGRect(x: 0.22, y: 0.04, width: 0.10, height: 0.03)),
        // Left column 2-line wrapped English paragraph
        OCRLineInput(text: "This is the first line of", topLeftBox: CGRect(x: 0.05, y: 0.16, width: 0.36, height: 0.032)),
        OCRLineInput(text: "the left column paragraph.", topLeftBox: CGRect(x: 0.05, y: 0.20, width: 0.33, height: 0.032)),
        // Right column independent 2-line wrapped Chinese paragraph (with 2-char first-line indent)
        OCRLineInput(text: "右侧分栏的第一行文字，", topLeftBox: CGRect(x: 0.56, y: 0.16, width: 0.34, height: 0.032)),
        OCRLineInput(text: "第二行紧接着自动合并成同段。", topLeftBox: CGRect(x: 0.52, y: 0.20, width: 0.38, height: 0.032)),
        // Bullet list items stay separate blocks
        OCRLineInput(text: "• First item", topLeftBox: CGRect(x: 0.05, y: 0.36, width: 0.25, height: 0.03)),
        OCRLineInput(text: "• Second item", topLeftBox: CGRect(x: 0.05, y: 0.40, width: 0.26, height: 0.03))
    ]

    let blocks = OCRLayoutClusterer.cluster(lines)
    #expect(blocks.count == 6)
    #expect(blocks.map(\.index) == [1, 2, 3, 4, 5, 6])
    #expect(blocks[0].text == "File")
    #expect(blocks[1].text == "Export")
    #expect(blocks[2].text == "This is the first line of the left column paragraph.")
    #expect(blocks[2].lineCount == 2)
    #expect(blocks[3].text == "右侧分栏的第一行文字，第二行紧接着自动合并成同段。")
    #expect(blocks[3].lineCount == 2)
    #expect(blocks[4].text == "• First item")
    #expect(blocks[5].text == "• Second item")
}

@Test func structuredTranslationPromptAndParserAlignBlocksAndStripMarkers() throws {
    let blocks = [
        OCRTextBlock(index: 1, text: "Settings", normalizedBox: CGRect(x: 0.1, y: 0.1, width: 0.2, height: 0.05)),
        OCRTextBlock(index: 2, text: "Enable automatic updates for all tools.", normalizedBox: CGRect(x: 0.1, y: 0.2, width: 0.6, height: 0.08), lineCount: 2),
        OCRTextBlock(index: 3, text: "Cancel", normalizedBox: CGRect(x: 0.7, y: 0.8, width: 0.15, height: 0.05))
    ]
    let request = try ChatRequestBuilder.make(
        endpoint: ChatEndpoint("http://localhost:8080/v1"),
        model: "fixture",
        key: nil,
        text: blocks.map(\.text).joined(separator: "\n\n"),
        blocks: blocks,
        target: .simplifiedChinese
    )
    let bodyData = try #require(request.httpBody)
    let body = try #require(JSONSerialization.jsonObject(with: bodyData) as? [String: Any])
    let messages = try #require(body["messages"] as? [[String: String]])
    #expect(messages[0]["content"]?.contains("[#1]") == true)
    #expect(messages[1]["content"] == "[#1]\nSettings\n\n[#2]\nEnable automatic updates for all tools.\n\n[#3]\nCancel")

    let rawModelOutput = """
    [#1]
    设置

    [#2]
    为所有工具启用自动更新。

    [#3]
    取消
    """
    let rawResponse = TranslationResponse(text: rawModelOutput, completion: .complete)
    let resolved = rawResponse.resolving(sourceBlocks: blocks)
    #expect(resolved.blocks.count == 3)
    #expect(resolved.blocks[0].translatedText == "设置")
    #expect(resolved.blocks[1].translatedText == "为所有工具启用自动更新。")
    #expect(resolved.blocks[2].translatedText == "取消")
    #expect(!resolved.text.contains("[#1]"))
    #expect(resolved.text == "设置\n\n为所有工具启用自动更新。\n\n取消")

    // Fallback when model drops markers but preserves paragraph count
    let unmarked = TranslationResponse(text: "设置\n\n为所有工具启用自动更新。\n\n取消", completion: .complete)
        .resolving(sourceBlocks: blocks)
    #expect(unmarked.blocks.map(\.translatedText) == ["设置", "为所有工具启用自动更新。", "取消"])

    // Fallback when model returns an unaligned single blob: blocks stay empty rather than misaligning boxes
    let singleBlob = TranslationResponse(text: "设置：为所有工具启用自动更新，或者取消。", completion: .complete)
        .resolving(sourceBlocks: blocks)
    #expect(singleBlob.blocks.isEmpty)
    #expect(singleBlob.text == "设置：为所有工具启用自动更新，或者取消。")
}

@Test func recognizeBlocksSamplesDarkAndLightCardBackgroundPalettes() async throws {
    let width = 1000, height = 600
    let context = try ImageCodec.context(width: width, height: height)
    context.setFillColor(CGColor(red: 0.97, green: 0.97, blue: 0.98, alpha: 1))
    context.fill(CGRect(x: 0, y: 0, width: width, height: height))
    let basePNG = try ImageCodec.png(#require(context.makeImage()))

    var document = AnnotationDocument(baseImageID: UUID(), pixels: try PixelSize(width: width, height: height))
    var darkCardStyle = AnnotationStyle()
    darkCardStyle.fill = .solid
    darkCardStyle.color = RGBAColor(red: 0.10, green: 0.12, blue: 0.16)
    let darkCard = Annotation(geometry: .shape(.rectangle, box: CGRect(x: 40, y: 320, width: 920, height: 220), rotation: 0), style: darkCardStyle)

    var darkTextOnLight = AnnotationStyle()
    darkTextOnLight.color = RGBAColor(red: 0.08, green: 0.08, blue: 0.10)
    darkTextOnLight.text.fontSize = 44
    let topHeading = Annotation(geometry: .text("LIGHT HEADER SECTION", box: CGRect(x: 80, y: 80, width: 800, height: 90)), style: darkTextOnLight)

    var lightTextOnDark = AnnotationStyle()
    lightTextOnDark.color = RGBAColor(red: 0.95, green: 0.96, blue: 0.98)
    lightTextOnDark.text.fontSize = 44
    let bottomCardText = Annotation(geometry: .text("DARK PANEL CONTENT", box: CGRect(x: 80, y: 390, width: 800, height: 90)), style: lightTextOnDark)

    try document.replace(with: [darkCard, topHeading, bottomCardText])
    let renderer = AnnotationRenderer()
    let image = try await renderer.renderImage(basePNG: basePNG, snapshot: document.snapshot())
    let rawBlocks = [
        OCRTextBlock(index: 1, text: "LIGHT HEADER SECTION", normalizedBox: CGRect(x: 0.08, y: 0.13, width: 0.50, height: 0.10)),
        OCRTextBlock(index: 2, text: "DARK PANEL CONTENT", normalizedBox: CGRect(x: 0.08, y: 0.65, width: 0.50, height: 0.10))
    ]
    let blocks = OCRService.attachBackgroundPalettes(rawBlocks, in: image)

    #expect(blocks.count == 2)
    let first = try #require(blocks.first)
    let second = try #require(blocks.last)
    #expect(first.background.red > 0.8)
    #expect(first.foreground.red < 0.25)
    #expect(second.background.red < 0.25)
    #expect(second.foreground.red > 0.8)
}
