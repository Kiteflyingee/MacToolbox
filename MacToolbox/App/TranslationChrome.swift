import AppKit
import MacToolboxCore

@MainActor
enum TranslationStyle {
    static let cardWidth: CGFloat = 356
    static let splitCardWidth: CGFloat = 392
    static let padding: CGFloat = 18
    static let textWidth = cardWidth - padding * 2
    static let splitTextWidth = splitCardWidth - padding * 2
    static let cardRadius: CGFloat = 18
    static let triggerSize = NSSize(width: 86, height: 34)
}

/// The clear host and the native material use the same silhouette. A layer's
/// cornerRadius alone does not reliably clip the visual-effect backdrop.
@MainActor
final class TranslationSurface: NSView {
    private let radius: CGFloat
    private let material = NSVisualEffectView()
    private var maskSize = NSSize.zero
    override var isOpaque: Bool { false }

    init(content: NSView, radius: CGFloat) {
        self.radius = radius
        super.init(frame: .zero)
        wantsLayer = true
        layer?.backgroundColor = NSColor.clear.cgColor
        layer?.cornerRadius = radius
        layer?.masksToBounds = true
        material.material = .popover
        material.blendingMode = .behindWindow
        material.state = .active
        material.alphaValue = 0.15
        material.translatesAutoresizingMaskIntoConstraints = false
        addSubview(material)
        content.translatesAutoresizingMaskIntoConstraints = false
        addSubview(content)
        NSLayoutConstraint.activate([
            material.leadingAnchor.constraint(equalTo: leadingAnchor),
            material.trailingAnchor.constraint(equalTo: trailingAnchor),
            material.topAnchor.constraint(equalTo: topAnchor),
            material.bottomAnchor.constraint(equalTo: bottomAnchor),
            content.leadingAnchor.constraint(equalTo: leadingAnchor),
            content.trailingAnchor.constraint(equalTo: trailingAnchor),
            content.topAnchor.constraint(equalTo: topAnchor),
            content.bottomAnchor.constraint(equalTo: bottomAnchor)
        ])
    }
    required init?(coder: NSCoder) { nil }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.windowBackgroundColor.withAlphaComponent(0.94).setFill()
        NSBezierPath(roundedRect: bounds, xRadius: radius, yRadius: radius).fill()
    }

    override func layout() {
        super.layout()
        guard bounds.size != maskSize, bounds.width > 0, bounds.height > 0 else { return }
        maskSize = bounds.size
        let radius = radius
        material.maskImage = NSImage(size: bounds.size, flipped: false) { rect in
            NSColor.black.setFill()
            NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius).fill()
            return true
        }
    }
}

@MainActor
final class TranslationAction: NSButton {
    enum Style { case trigger, quiet, icon }
    var onAction: (() -> Void)?
    private let appearanceStyle: Style
    private let originalTitle: String
    private let originalSymbol: String
    private var symbol: String
    private var hovered = false
    private var tracking: NSTrackingArea?

    init(_ title: String, symbol: String, style: Style = .quiet, action: (() -> Void)? = nil) {
        self.originalTitle = title
        self.originalSymbol = symbol
        self.symbol = symbol
        self.appearanceStyle = style
        self.onAction = action
        super.init(frame: .zero)
        self.title = title
        isBordered = false
        setButtonType(.momentaryPushIn)
        target = self
        self.action = #selector(performAction)
        font = .systemFont(ofSize: style == .trigger ? 13 : 12, weight: .medium)
        setAccessibilityLabel(title)
        heightAnchor.constraint(equalToConstant: intrinsicContentSize.height).isActive = true
        widthAnchor.constraint(equalToConstant: intrinsicContentSize.width).isActive = true
    }
    required init?(coder: NSCoder) { nil }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override var intrinsicContentSize: NSSize {
        switch appearanceStyle {
        case .trigger: return TranslationStyle.triggerSize
        case .icon: return NSSize(width: 24, height: 24)
        case .quiet:
            let width = (originalTitle as NSString).size(withAttributes: [.font: NSFont.systemFont(ofSize: 12, weight: .medium)]).width
            return NSSize(width: ceil(width) + 36, height: 28)
        }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                                  owner: self, userInfo: nil)
        addTrackingArea(area); tracking = area
    }
    override func mouseEntered(with event: NSEvent) { hovered = true; needsDisplay = true }
    override func mouseExited(with event: NSEvent) { hovered = false; needsDisplay = true }
    override func highlight(_ flag: Bool) { super.highlight(flag); needsDisplay = true }
    override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); needsDisplay = true }
    @objc private func performAction() { onAction?() }

    override func draw(_ dirtyRect: NSRect) {
        let pressed = cell?.isHighlighted == true
        if hovered || pressed {
            NSColor.controlAccentColor.withAlphaComponent(pressed ? 0.15 : 0.08).setFill()
            let radius: CGFloat = appearanceStyle == .trigger ? bounds.height / 2 : 7
            NSBezierPath(roundedRect: bounds, xRadius: radius, yRadius: radius).fill()
        }
        let foreground: NSColor = appearanceStyle == .icon ? .labelColor.withAlphaComponent(0.65) : .labelColor
        let isDark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let accent = isDark ? NSColor.controlAccentColor.blended(withFraction: 0.35, of: .white) ?? .controlAccentColor : .controlAccentColor
        let iconColor: NSColor = appearanceStyle == .icon ? foreground : accent
        let iconSize: CGFloat = appearanceStyle == .trigger ? 15 : appearanceStyle == .icon ? 10 : 12
        let attributes: [NSAttributedString.Key: Any] = [
            .font: font ?? NSFont.systemFont(ofSize: 12, weight: .medium),
            .foregroundColor: isEnabled ? foreground : foreground.withAlphaComponent(0.4)
        ]
        let textSize = (title as NSString).size(withAttributes: attributes)
        let gap: CGFloat = title.isEmpty ? 0 : 6
        let width = iconSize + gap + (title.isEmpty ? 0 : textSize.width)
        let x = (bounds.width - width) / 2
        let config = NSImage.SymbolConfiguration(pointSize: iconSize, weight: .medium)
            .applying(.init(paletteColors: [iconColor]))
        NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?
            .withSymbolConfiguration(config)?
            .draw(in: NSRect(x: x, y: (bounds.height-iconSize)/2, width: iconSize, height: iconSize),
                  from: .zero, operation: .sourceOver, fraction: isEnabled ? 1 : 0.4,
                  respectFlipped: true, hints: nil)
        if !title.isEmpty {
            (title as NSString).draw(at: NSPoint(x: x+iconSize+gap, y: (bounds.height-textSize.height)/2),
                                    withAttributes: attributes)
        }
        if window?.firstResponder === self, NSApp.isFullKeyboardAccessEnabled {
            NSColor.keyboardFocusIndicatorColor.setStroke()
            let ring = NSBezierPath(roundedRect: bounds.insetBy(dx: 2, dy: 2), xRadius: 6, yRadius: 6)
            ring.lineWidth = 2; ring.stroke()
        }
    }

    func confirmCopy() {
        if !originalTitle.isEmpty { title = "已复制" }
        symbol = "checkmark"; needsDisplay = true
        setAccessibilityLabel("译文已复制")
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(1.4))
            guard let self else { return }
            self.title = self.originalTitle; self.symbol = self.originalSymbol
            self.setAccessibilityLabel(self.originalTitle); self.needsDisplay = true
        }
    }
}

@MainActor
final class TranslationModeSwitch: NSView {
    var selectedMode: ScreenshotTranslationMode {
        didSet { if oldValue != selectedMode { needsDisplay = true } }
    }
    var onSelect: ((ScreenshotTranslationMode) -> Void)?
    private var hoveredIndex: Int?
    private var tracking: NSTrackingArea?
    private let modes = ScreenshotTranslationMode.allCases

    init(selected: ScreenshotTranslationMode, onSelect: @escaping (ScreenshotTranslationMode) -> Void) {
        self.selectedMode = selected
        self.onSelect = onSelect
        super.init(frame: NSRect(x: 0, y: 0, width: 152, height: 26))
        setAccessibilityLabel("截图翻译显示模式切换")
        heightAnchor.constraint(equalToConstant: 26).isActive = true
        widthAnchor.constraint(equalToConstant: 152).isActive = true
    }
    required init?(coder: NSCoder) { nil }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                                  owner: self, userInfo: nil)
        addTrackingArea(area); tracking = area
    }

    private func index(at point: CGPoint) -> Int? {
        guard bounds.contains(point), !modes.isEmpty else { return nil }
        let width = bounds.width / CGFloat(modes.count)
        return max(0, min(modes.count - 1, Int(point.x / max(1, width))))
    }

    override func mouseMoved(with event: NSEvent) {
        let next = index(at: convert(event.locationInWindow, from: nil))
        if next != hoveredIndex { hoveredIndex = next; needsDisplay = true }
    }
    override func mouseExited(with event: NSEvent) {
        if hoveredIndex != nil { hoveredIndex = nil; needsDisplay = true }
    }
    override func mouseDown(with event: NSEvent) {
        guard let idx = index(at: convert(event.locationInWindow, from: nil)) else { return }
        let mode = modes[idx]
        guard mode != selectedMode else { return }
        selectedMode = mode
        onSelect?(mode)
    }

    override func draw(_ dirtyRect: NSRect) {
        let isDark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        NSColor.labelColor.withAlphaComponent(isDark ? 0.10 : 0.06).setFill()
        NSBezierPath(roundedRect: bounds, xRadius: 8, yRadius: 8).fill()

        let segmentWidth = (bounds.width - 4) / CGFloat(modes.count)
        for (idx, mode) in modes.enumerated() {
            let rect = NSRect(x: 2 + CGFloat(idx) * segmentWidth, y: 2, width: segmentWidth, height: bounds.height - 4)
            let isSelected = mode == selectedMode
            if isSelected {
                NSColor.controlAccentColor.withAlphaComponent(isDark ? 0.28 : 0.14).setFill()
                let pill = NSBezierPath(roundedRect: rect, xRadius: 6, yRadius: 6)
                pill.fill()
                NSColor.controlAccentColor.withAlphaComponent(isDark ? 0.55 : 0.35).setStroke()
                pill.lineWidth = 1
                pill.stroke()
            } else if hoveredIndex == idx {
                NSColor.labelColor.withAlphaComponent(0.06).setFill()
                NSBezierPath(roundedRect: rect, xRadius: 6, yRadius: 6).fill()
            }
            let fg: NSColor = isSelected
                ? (isDark ? (NSColor.controlAccentColor.blended(withFraction: 0.45, of: .white) ?? .labelColor) : .controlAccentColor)
                : .secondaryLabelColor
            let attrs: [NSAttributedString.Key: Any] = [
                .font: NSFont.systemFont(ofSize: 11.5, weight: isSelected ? .semibold : .medium),
                .foregroundColor: fg
            ]
            let title = mode.title as NSString
            let size = title.size(withAttributes: attrs)
            title.draw(at: NSPoint(x: rect.midX - size.width / 2, y: rect.midY - size.height / 2), withAttributes: attrs)
        }
    }
}

@MainActor
final class TranslationHoldButton: NSButton {
    var onHoldChanged: ((Bool) -> Void)?
    private var hovered = false
    private var holding = false
    private var tracking: NSTrackingArea?

    init(_ title: String = "按住看原图 ⌥", onHoldChanged: @escaping (Bool) -> Void) {
        self.onHoldChanged = onHoldChanged
        super.init(frame: .zero)
        self.title = title
        isBordered = false
        font = .systemFont(ofSize: 11.5, weight: .medium)
        setAccessibilityLabel(title)
        let width = ceil((title as NSString).size(withAttributes: [.font: NSFont.systemFont(ofSize: 11.5, weight: .medium)]).width) + 32
        heightAnchor.constraint(equalToConstant: 26).isActive = true
        widthAnchor.constraint(equalToConstant: width).isActive = true
    }
    required init?(coder: NSCoder) { nil }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                                  owner: self, userInfo: nil)
        addTrackingArea(area); tracking = area
    }
    override func mouseEntered(with event: NSEvent) { hovered = true; needsDisplay = true }
    override func mouseExited(with event: NSEvent) { hovered = false; needsDisplay = true }

    override func mouseDown(with event: NSEvent) {
        holding = true; needsDisplay = true
        onHoldChanged?(true)
        if let window {
            while let next = window.nextEvent(matching: [.leftMouseUp, .leftMouseDragged]) {
                if next.type == .leftMouseUp { break }
            }
        }
        holding = false; needsDisplay = true
        onHoldChanged?(false)
    }

    override func draw(_ dirtyRect: NSRect) {
        let isDark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        if holding || hovered {
            NSColor.controlAccentColor.withAlphaComponent(holding ? 0.18 : 0.09).setFill()
        } else {
            NSColor.labelColor.withAlphaComponent(isDark ? 0.08 : 0.05).setFill()
        }
        NSBezierPath(roundedRect: bounds, xRadius: 7, yRadius: 7).fill()

        let accent = isDark ? NSColor.controlAccentColor.blended(withFraction: 0.35, of: .white) ?? .controlAccentColor : .controlAccentColor
        let fg: NSColor = holding ? accent : .labelColor
        let iconSize: CGFloat = 12
        let attrs: [NSAttributedString.Key: Any] = [
            .font: font ?? NSFont.systemFont(ofSize: 11.5, weight: .medium),
            .foregroundColor: fg
        ]
        let textSize = (title as NSString).size(withAttributes: attrs)
        let gap: CGFloat = 5
        let total = iconSize + gap + textSize.width
        let startX = (bounds.width - total) / 2
        let config = NSImage.SymbolConfiguration(pointSize: iconSize, weight: .medium)
            .applying(.init(paletteColors: [accent]))
        NSImage(systemSymbolName: holding ? "eye.fill" : "eye", accessibilityDescription: nil)?
            .withSymbolConfiguration(config)?
            .draw(in: NSRect(x: startX, y: (bounds.height - iconSize) / 2, width: iconSize, height: iconSize),
                  from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
        (title as NSString).draw(at: NSPoint(x: startX + iconSize + gap, y: (bounds.height - textSize.height) / 2),
                                 withAttributes: attrs)
    }
}

@MainActor
final class TranslationBlockCardView: NSView {
    let blockIndex: Int
    var isHighlighted = false {
        didSet {
            guard oldValue != isHighlighted else { return }
            refreshBadgeAppearance()
            needsDisplay = true
        }
    }
    var onHoverChanged: ((Bool) -> Void)?
    var onSelect: (() -> Void)?
    private let badgeField: NSTextField
    private let badgeBox: NSView
    private let sourceField: NSTextField
    private let translatedField: NSTextField
    private var tracking: NSTrackingArea?

    init(block: TranslatedBlock, width: CGFloat, showFullSource: Bool = false,
         onCopy: @escaping (String, TranslationAction) -> Void) {
        self.blockIndex = block.index
        self.badgeField = NSTextField(labelWithString: "#\(block.index)")
        self.badgeBox = NSView(frame: .zero)
        let oneLineSource = block.sourceText.split(whereSeparator: \.isNewline).joined(separator: " ")
        self.sourceField = NSTextField(wrappingLabelWithString: showFullSource ? block.sourceText : oneLineSource)
        self.translatedField = NSTextField(wrappingLabelWithString: block.translatedText)
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false

        badgeBox.wantsLayer = true
        badgeBox.layer?.cornerRadius = 5
        badgeBox.translatesAutoresizingMaskIntoConstraints = false

        badgeField.font = .monospacedDigitSystemFont(ofSize: 10.5, weight: .semibold)
        badgeField.translatesAutoresizingMaskIntoConstraints = false
        badgeBox.addSubview(badgeField)

        sourceField.font = .systemFont(ofSize: 11.5)
        sourceField.textColor = .secondaryLabelColor
        sourceField.maximumNumberOfLines = showFullSource ? 3 : 1
        sourceField.lineBreakMode = .byTruncatingTail
        sourceField.toolTip = block.sourceText
        sourceField.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let copyButton = TranslationAction("", symbol: "doc.on.doc", style: .icon)
        copyButton.toolTip = "复制此段译文"
        copyButton.setAccessibilityLabel("复制第 \(block.index) 段译文")
        copyButton.onAction = { [weak copyButton] in
            guard let copyButton else { return }
            onCopy(block.translatedText, copyButton)
        }

        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)

        let header = stack([badgeBox, sourceField, spacer, copyButton], horizontal: true, spacing: 6)
        let innerWidth = width - 20
        header.widthAnchor.constraint(equalToConstant: innerWidth).isActive = true

        translatedField.font = .systemFont(ofSize: 14)
        translatedField.textColor = .labelColor
        translatedField.isSelectable = true
        translatedField.allowsEditingTextAttributes = false
        translatedField.preferredMaxLayoutWidth = innerWidth
        translatedField.widthAnchor.constraint(equalToConstant: innerWidth).isActive = true

        let body = stack([header, translatedField], horizontal: false, spacing: 5)
        body.translatesAutoresizingMaskIntoConstraints = false
        addSubview(body)

        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: width),
            badgeField.leadingAnchor.constraint(equalTo: badgeBox.leadingAnchor, constant: 6),
            badgeField.trailingAnchor.constraint(equalTo: badgeBox.trailingAnchor, constant: -6),
            badgeField.topAnchor.constraint(equalTo: badgeBox.topAnchor, constant: 2),
            badgeField.bottomAnchor.constraint(equalTo: badgeBox.bottomAnchor, constant: -2),
            body.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
            body.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10),
            body.topAnchor.constraint(equalTo: topAnchor, constant: 8),
            body.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -8)
        ])
        refreshBadgeAppearance()
    }
    required init?(coder: NSCoder) { nil }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    func update(with block: TranslatedBlock) {
        badgeField.stringValue = "#\(block.index)"
        sourceField.stringValue = block.sourceText.split(whereSeparator: \.isNewline).joined(separator: " ")
        sourceField.toolTip = block.sourceText
        translatedField.stringValue = block.translatedText
        needsLayout = true
        needsDisplay = true
    }

    private func refreshBadgeAppearance() {
        let isDark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        if isHighlighted {
            badgeBox.layer?.backgroundColor = NSColor.controlAccentColor.cgColor
            badgeField.textColor = .white
        } else {
            badgeBox.layer?.backgroundColor = NSColor.labelColor.withAlphaComponent(isDark ? 0.14 : 0.08).cgColor
            badgeField.textColor = .secondaryLabelColor
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        refreshBadgeAppearance()
        needsDisplay = true
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                                  owner: self, userInfo: nil)
        addTrackingArea(area); tracking = area
    }
    override func mouseEntered(with event: NSEvent) { onHoverChanged?(true) }
    override func mouseExited(with event: NSEvent) { onHoverChanged?(false) }
    override func mouseDown(with event: NSEvent) { onSelect?(); super.mouseDown(with: event) }

    override func draw(_ dirtyRect: NSRect) {
        let isDark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let path = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.75, dy: 0.75), xRadius: 10, yRadius: 10)
        if isHighlighted {
            NSColor.controlAccentColor.withAlphaComponent(isDark ? 0.20 : 0.10).setFill()
            path.fill()
            NSColor.controlAccentColor.withAlphaComponent(isDark ? 0.85 : 0.70).setStroke()
            path.lineWidth = 1.5
            path.stroke()
        } else {
            NSColor.labelColor.withAlphaComponent(isDark ? 0.06 : 0.035).setFill()
            path.fill()
            NSColor.separatorColor.withAlphaComponent(0.35).setStroke()
            path.lineWidth = 1
            path.stroke()
        }
    }
}
