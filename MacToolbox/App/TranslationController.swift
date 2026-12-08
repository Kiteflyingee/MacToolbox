import AppKit
import MacToolboxCore

@MainActor
private final class TranslationPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
    var onEscape: (() -> Void)?
    override func cancelOperation(_ sender: Any?) { onEscape?() }
}

@MainActor
private final class FlippedDocumentView: NSView {
    override var isFlipped: Bool { true }
}

@MainActor
final class TranslationController: NSObject, NSWindowDelegate {
    private unowned let coordinator: AppCoordinator
    private var state = TranslationStateMachine()
    private let panel = TranslationPanel(contentRect: .zero,
        styleMask: [.nonactivatingPanel, .borderless], backing: .buffered, defer: false)
    private let ocr = OCRService()
    private var extraction: Task<Void, Never>?
    private var screenshotPNG: Data?
    private var ocrErrorMessage: String?
    private var onClose: (() -> Void)?
    private var network: Task<Void, Never>?
    private var expiry: Task<Void, Never>?
    private var monitors: [Any] = []
    private var observer: NSObjectProtocol?
    private var sourcePID: pid_t?
    private var flowPresentedAt: TimeInterval?
    private var fixtureIsPinned = false
    private var fixtureExportDirectory: URL?
    private var targetChangeID = UUID()
    private var shownButtons = 0
    private var lastCloseReason = "none"
    private var manualPanelOrigin: CGPoint?
    private var isPositioningPanel = false
    private var blockCards: [Int: TranslationBlockCardView] = [:]
    private var splitScrollView: NSScrollView?
    private var inspectorCard: TranslationBlockCardView?
    private var activeBlockIndex: Int?
    var isScreenshotTranslationActive: Bool { state.currentOrigin?.isScreenshot == true }
    var isInteracting: Bool { panel.isVisible && (panel.isKeyWindow || NSMouseInRect(NSEvent.mouseLocation, panel.frame, false)) }
    var diagnostics: [String: Any] {
        let isButton: Bool
        if case .button = state.phase { isButton = true } else { isButton = false }
        return ["panelVisible": panel.isVisible,"isButton": isButton,"shownButtons": shownButtons,
                "lastCloseReason": lastCloseReason,"sourcePID": sourcePID ?? 0,
                "screenshotMode": coordinator.screenshotTranslationMode.rawValue]
    }

    init(coordinator: AppCoordinator) {
        self.coordinator = coordinator
        super.init()
        panel.title = "翻译"; panel.isReleasedWhenClosed = false
        panel.isOpaque = false; panel.backgroundColor = .clear; panel.hasShadow = true
        panel.hidesOnDeactivate = false
        panel.isMovableByWindowBackground = true
        panel.onEscape = { [weak self] in self?.close() }
        panel.becomesKeyOnlyIfNeeded = true
        panel.level = .init(rawValue: NSWindow.Level.floating.rawValue+2)
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.delegate = self
    }

    func windowDidMove(_ notification: Notification) {
        guard !isPositioningPanel, panel.isVisible else { return }
        manualPanelOrigin = panel.frame.origin
    }

    private func installDismissMonitors() {
        if monitors.isEmpty {
            if let monitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown], handler: { [weak self] event in
                let timestamp = event.timestamp
                Task { @MainActor in
                    guard let self, !self.fixtureIsPinned, let presented = self.flowPresentedAt, timestamp >= presented else { return }
                    self.close(reason: "outside-click")
                }
            }) { monitors.append(monitor) }
            if let monitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown], handler: { [weak self] event in
                MainActor.assumeIsolated {
                    guard let self, !self.fixtureIsPinned, event.window !== self.panel else { return }
                    if self.isScreenshotTranslationActive, event.window === self.coordinator.captureController.captureWindow {
                        return
                    }
                    self.close(reason: "own-window-click")
                }
                return event
            }) { monitors.append(monitor) }
        }
        if observer == nil {
            observer = NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { [weak self] notification in
                let pid = (notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)?.processIdentifier
                MainActor.assumeIsolated {
                    guard let self, !self.fixtureIsPinned, let pid, pid != ProcessInfo.processInfo.processIdentifier, pid != self.sourcePID else { return }
                    self.close(reason: "front-app-changed")
                }
            }
        }
    }

    private func removeDismissMonitors() {
        for monitor in monitors { NSEvent.removeMonitor(monitor) }
        monitors.removeAll()
        if let observer {
            NSWorkspace.shared.notificationCenter.removeObserver(observer)
            self.observer = nil
        }
    }

    func externalCopy(count: Int, text: String?) {
        if case .selection? = state.currentOrigin { return }
        let previous = state.activeRequest?.id
        state.externalVersionChanged(count, allowsCandidates: !coordinator.ownInteraction)
        if previous != state.activeRequest?.id { network?.cancel() }
        if let text {
            _ = state.offerClipboardText(text, changeCount: count, anchor: NSEvent.mouseLocation, allowsCandidates: !coordinator.ownInteraction)
        }
        if case .button(let snapshot) = state.phase {
            presentButton(snapshot, pid: NSWorkspace.shared.frontmostApplication?.processIdentifier)
        }
        render()
    }

    func selectedText(_ text: String, anchor: CGPoint, pid: pid_t) {
        guard !coordinator.ownInteraction, !coordinator.broker.isSensitiveText(text),
              let snapshot = state.offerSelectionText(text, anchor: anchor, allowsCandidates: true) else { return }
        network?.cancel(); extraction?.cancel()
        presentButton(snapshot, pid: pid); render()
    }

    private func presentButton(_ snapshot: TranslationSnapshot, pid: pid_t?) {
        shownButtons += 1
        manualPanelOrigin = nil
        flowPresentedAt = ProcessInfo.processInfo.systemUptime; sourcePID = pid
        installDismissMonitors()
        expiry?.cancel()
        expiry = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(8))
            guard !Task.isCancelled, let self else { return }
            if case .button(let current) = self.state.phase,current.id == snapshot.id { self.lastCloseReason = "expired" }
            self.state.expireButton(snapshotID: snapshot.id); self.render()
        }
    }

    func translateScreenshot(png: Data, captureID: UUID, revision: UInt64, anchor: CGPoint,
                             selectionScreenRect: CGRect? = nil, onClose: @escaping () -> Void) {
        close()
        self.onClose = onClose; screenshotPNG = png
        manualPanelOrigin = nil; activeBlockIndex = nil
        flowPresentedAt = ProcessInfo.processInfo.systemUptime
        sourcePID = NSWorkspace.shared.frontmostApplication?.processIdentifier
        installDismissMonitors()
        let ticket = state.beginScreenshot(captureID: captureID, revision: revision,
                                           anchor: anchor, selectionScreenRect: selectionScreenRect)
        startOCR(ticket)
    }

    private func startOCR(_ ticket: OCRTicket) {
        guard let png = screenshotPNG else { return }
        ocrErrorMessage = nil; syncCaptureOverlay(); render()
        extraction?.cancel()
        extraction = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let service = try await self.coordinator.settings.configuredService()
                let blocks = try await self.ocr.recognizeBlocks(png: png)
                let text = blocks.map(\.text).joined(separator: "\n\n")
                guard let request = self.state.completeOCR(ticket, text: text, blocks: blocks,
                    settingsRevision: service.settingsRevision,
                    target: self.coordinator.translationTarget) else { return }
                self.syncCaptureOverlay()
                self.launch(request, service: service)
            } catch is CancellationError { }
            catch {
                if self.state.failOCR(ticket, error: (error as? TranslationError) ?? .recognitionFailed) {
                    self.ocrErrorMessage = errorMessage(error); self.syncCaptureOverlay(); self.render()
                }
            }
        }
    }

    func close(reason: String = "explicit") {
        lastCloseReason = reason
        targetChangeID = UUID()
        state.close(); network?.cancel(); network = nil; expiry?.cancel(); expiry = nil
        extraction?.cancel(); extraction = nil; screenshotPNG = nil
        flowPresentedAt = nil; manualPanelOrigin = nil; activeBlockIndex = nil
        blockCards.removeAll(); splitScrollView = nil; inspectorCard = nil
        removeDismissMonitors()
        panel.orderOut(nil)
        let callback = onClose; onClose = nil; callback?()
    }
    func settingsChanged() { state.settingsChanged(); close() }
    func windowShouldClose(_ sender: NSWindow) -> Bool { close(); return false }

    #if DEBUG
    /// Uses the actual translation state/network/UI with a caller-supplied fixture
    /// and isolated profile. Never enabled in ordinary launches.
    func beginFixture(text: String, exportDirectory: URL?) {
        fixtureIsPinned = true
        fixtureExportDirectory = exportDirectory
        let bounds = NSScreen.main?.visibleFrame ?? CGRect(x: 0, y: 0, width: 1024, height: 768)
        selectedText(text, anchor: CGPoint(x: bounds.midX-180, y: bounds.midY+120),
                     pid: ProcessInfo.processInfo.processIdentifier)
        expiry?.cancel(); expiry = nil
    }
    #endif

    private func request(_ snapshot: TranslationSnapshot, retry: Bool = false) {
        expiry?.cancel()
        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let service = try await self.coordinator.settings.configuredService()
                let ticket = retry ? self.state.retry(snapshotID: snapshot.id, settingsRevision: service.settingsRevision)
                    : self.state.click(snapshotID: snapshot.id, settingsRevision: service.settingsRevision,
                                       target: self.coordinator.translationTarget)
                guard let ticket else { self.render(); return }
                self.launch(ticket, service: service)
            } catch {
                guard case .button(let current) = self.state.phase, current.id == snapshot.id else { return }
                self.showContent([self.message(errorMessage(error)),
                    TranslationAction("打开设置", symbol: "gearshape") { [weak self] in self?.coordinator.showSettings() }],
                    anchor: snapshot.anchor, title: "翻译设置")
            }
        }
    }

    private func launch(_ ticket: TranslationTicket, service: ConfiguredTranslationService) {
        network?.cancel(); syncCaptureOverlay(); render()
        network = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let result = try await self.coordinator.client.translate(
                    endpoint: service.endpoint,
                    model: service.model,
                    key: service.key,
                    text: ticket.snapshot.text,
                    blocks: ticket.snapshot.blocks,
                    target: ticket.target
                )
                try Task.checkCancellation()
                if self.state.complete(ticket, response: result) {
                    if self.activeBlockIndex == nil {
                        self.activeBlockIndex = result.blocks.first?.index
                    }
                    self.syncCaptureOverlay()
                    self.render()
                }
            } catch is CancellationError { }
            catch {
                guard !Task.isCancelled else { return }
                if self.state.fail(ticket, error: (error as? TranslationError) ?? .transport) {
                    self.syncCaptureOverlay()
                    self.render()
                }
            }
        }
    }

    private func syncCaptureOverlay() {
        let mode = coordinator.screenshotTranslationMode
        switch state.phase {
        case .extracting(let ticket):
            coordinator.captureController.updateTranslationOverlay(
                captureID: ticket.captureID, mode: mode, ocrBlocks: [], translatedBlocks: [], isLoading: true)
        case .loading(let ticket):
            guard case .screenshot(let captureID, _) = ticket.snapshot.origin else { return }
            coordinator.captureController.updateTranslationOverlay(
                captureID: captureID, mode: mode, ocrBlocks: ticket.snapshot.blocks, translatedBlocks: [], isLoading: true)
        case .ready(let ticket, let result):
            guard case .screenshot(let captureID, _) = ticket.snapshot.origin else { return }
            coordinator.captureController.updateTranslationOverlay(
                captureID: captureID, mode: mode, ocrBlocks: ticket.snapshot.blocks, translatedBlocks: result.blocks, isLoading: false)
        case .failure(.ocr(let ticket, _)):
            coordinator.captureController.updateTranslationOverlay(
                captureID: ticket.captureID, mode: mode, ocrBlocks: [], translatedBlocks: [], isLoading: false)
        case .failure(.text(let snapshot, _, _)):
            guard case .screenshot(let captureID, _) = snapshot.origin else { return }
            coordinator.captureController.updateTranslationOverlay(
                captureID: captureID, mode: mode, ocrBlocks: snapshot.blocks, translatedBlocks: [], isLoading: false)
        default:
            break
        }
    }

    func canvasHoveredBlock(_ index: Int?) {
        guard case .ready(let ticket, let result) = state.phase,
              ticket.snapshot.origin.isScreenshot, !result.blocks.isEmpty else { return }
        updateHighlightedBlock(index, scrollCardIntoView: false, updateInspector: index != nil, notifyCanvas: false)
    }

    func canvasSelectedBlock(_ index: Int) {
        guard case .ready(let ticket, let result) = state.phase,
              ticket.snapshot.origin.isScreenshot, !result.blocks.isEmpty else { return }
        activeBlockIndex = index
        updateHighlightedBlock(index, scrollCardIntoView: true, updateInspector: true, notifyCanvas: false)
    }

    private func panelHoveredBlock(_ index: Int?) {
        guard case .ready(let ticket, _) = state.phase,
              case .screenshot(let captureID, _) = ticket.snapshot.origin else { return }
        updateHighlightedBlock(index, scrollCardIntoView: false, updateInspector: false, notifyCanvas: true, captureID: captureID)
    }

    private func panelSelectedBlock(_ index: Int) {
        guard case .ready(let ticket, _) = state.phase,
              case .screenshot(let captureID, _) = ticket.snapshot.origin else { return }
        activeBlockIndex = index
        updateHighlightedBlock(index, scrollCardIntoView: false, updateInspector: false, notifyCanvas: true, captureID: captureID)
    }

    private func updateHighlightedBlock(_ index: Int?, scrollCardIntoView: Bool, updateInspector: Bool,
                                        notifyCanvas: Bool, captureID: UUID? = nil) {
        let effectiveIndex = index ?? activeBlockIndex
        for (cardIndex, card) in blockCards {
            card.isHighlighted = (cardIndex == index) || (index == nil && cardIndex == activeBlockIndex)
        }
        if scrollCardIntoView, let targetIdx = index, let card = blockCards[targetIdx] {
            card.scrollToVisible(card.bounds.insetBy(dx: 0, dy: -6))
        }
        if updateInspector, let targetIdx = effectiveIndex,
           case .ready(_, let result) = state.phase,
           let block = result.blocks.first(where: { $0.index == targetIdx }),
           let inspector = inspectorCard {
            inspector.update(with: block)
            inspector.isHighlighted = index != nil
            refitCurrentPanelHeight()
        }
        if notifyCanvas, let captureID {
            coordinator.captureController.setTranslationExternalHighlight(captureID: captureID, index: index)
        }
    }

    private func refitCurrentPanelHeight() {
        guard let bubble = panel.contentView as? TranslationSurface,
              let root = bubble.subviews.last else { return }
        panel.layoutIfNeeded()
        let width = panel.frame.width
        let targetHeight = max(80, ceil(root.fittingSize.height))
        guard abs(panel.frame.height - targetHeight) >= 1 else { return }
        let topY = panel.frame.maxY
        isPositioningPanel = true
        panel.setContentSize(NSSize(width: width, height: targetHeight))
        let screen = NSScreen.screens.first { $0.frame.intersects(panel.frame) } ?? NSScreen.main
        let bounds = screen?.visibleFrame ?? CGRect(x: 0, y: 0, width: 1024, height: 768)
        let clampedY = max(bounds.minY, min(topY - targetHeight, bounds.maxY - targetHeight))
        panel.setFrameOrigin(CGPoint(x: panel.frame.minX, y: clampedY))
        isPositioningPanel = false
        bubble.layoutSubtreeIfNeeded()
        panel.invalidateShadow()
    }

    private func copyString(_ value: String, button: TranslationAction?) {
        Task { @MainActor [weak self, weak button] in
            guard let self else { return }
            do {
                try await self.coordinator.broker.write(.text(TextPayload(plain: value)), origin: .translationResultCopy)
                button?.confirmCopy()
            } catch { self.coordinator.status = errorMessage(error) }
        }
    }

    private func render() {
        blockCards.removeAll(); splitScrollView = nil; inspectorCard = nil
        switch state.phase {
        case .hidden:
            removeDismissMonitors()
            panel.orderOut(nil)
        case .button(let snapshot):
            let button = TranslationAction("翻译", symbol: "character.bubble", style: .trigger) { [weak self] in self?.request(snapshot) }
            showContent([button], anchor: snapshot.anchor, compact: true)
        case .loading(let ticket):
            let spinner = NSProgressIndicator()
            spinner.style = .spinning; spinner.controlSize = .small
            spinner.startAnimation(nil)
            let hint = ticket.snapshot.blocks.count >= 2
                ? "已识别 \(ticket.snapshot.blocks.count) 处区块，正在按块对齐翻译…"
                : "译文将显示在这里。"
            showContent([targetPicker(ticket.snapshot), row([spinner, label("正在翻译…", size: 14), spacer()]),
                         message(hint, secondary: true)],
                        anchor: ticket.snapshot.anchor,
                        selectionScreenRect: ticket.snapshot.selectionScreenRect)
        case .ready(let ticket, let result):
            if case .screenshot(let captureID, _) = ticket.snapshot.origin, !result.blocks.isEmpty {
                renderStructuredScreenshotReady(ticket: ticket, result: result, captureID: captureID)
                return
            }
            let width = TranslationStyle.textWidth
            let text = BrokerTextView(frame: CGRect(x: 0, y: 0, width: width, height: 180))
            text.isEditable = false; text.isSelectable = true; text.isRichText = false
            text.font = .systemFont(ofSize: 15); text.textColor = .labelColor; text.drawsBackground = false
            text.textContainerInset = .zero
            text.textContainer?.lineFragmentPadding = 0
            let paragraph = NSMutableParagraphStyle()
            paragraph.lineSpacing = 3; paragraph.paragraphSpacing = 8
            text.defaultParagraphStyle = paragraph
            text.string = result.text
            text.isVerticallyResizable = true; text.isHorizontallyResizable = false
            text.textContainer?.widthTracksTextView = true
            text.textContainer?.containerSize = NSSize(width: width, height: CGFloat.greatestFiniteMagnitude)
            text.maxSize = NSSize(width: width, height: CGFloat.greatestFiniteMagnitude)
            if let container = text.textContainer { text.layoutManager?.ensureLayout(for: container) }
            let glyphHeight = text.textContainer.flatMap { text.layoutManager?.usedRect(for: $0).height } ?? 20
            let textHeight = max(28, min(240, ceil(glyphHeight)+2))
            text.minSize = .zero; text.autoresizingMask = [.width]
            text.setFrameSize(NSSize(width: width, height: max(textHeight, ceil(glyphHeight)+2)))
            text.setAccessibilityLabel("译文，可选中文字后复制")
            text.copyText = { [weak self] value in try await self?.coordinator.broker.write(.text(TextPayload(plain: value)), origin: .translationResultCopy) }
            text.onEscape = { [weak self] in self?.close() }
            let scroll = NSScrollView(frame: CGRect(x: 0, y: 0, width: width, height: textHeight))
            scroll.documentView = text; scroll.hasVerticalScroller = true
            scroll.scrollerStyle = .overlay
            scroll.autohidesScrollers = true
            scroll.drawsBackground = false; scroll.borderType = .noBorder
            scroll.contentView.drawsBackground = false
            scroll.heightAnchor.constraint(equalToConstant: textHeight).isActive = true
            scroll.widthAnchor.constraint(equalToConstant: width).isActive = true
            let copy = TranslationAction("复制译文", symbol: "doc.on.doc")
            copy.onAction = { [weak self, weak copy] in self?.copyString(result.text, button: copy) }
            let caption = result.completion == .truncated ? "译文可能不完整"
                : result.completion == .unknown ? "完整性未确认"
                : "原文自动识别"
            let footerLabel = label(caption, size: 11)
            showContent([targetPicker(ticket.snapshot), scroll, row([footerLabel, spacer(), copy])],
                        anchor: ticket.snapshot.anchor,
                        selectionScreenRect: ticket.snapshot.selectionScreenRect,
                        title: "译文")
            scroll.contentView.scroll(to: .zero)
            scroll.reflectScrolledClipView(scroll.contentView)
            text.scrollRangeToVisible(NSRange(location: 0, length: 0))
        case .failure(.text(let snapshot, _, let error)):
            showContent([targetPicker(snapshot), message(errorMessage(error)), row([
                TranslationAction("重试", symbol: "arrow.clockwise") { [weak self] in self?.request(snapshot, retry: true) },
                spacer(), TranslationAction("设置", symbol: "gearshape") { [weak self] in self?.coordinator.showSettings() }
            ])], anchor: snapshot.anchor, selectionScreenRect: snapshot.selectionScreenRect, title: "翻译未完成")
        case .extracting(let ticket):
            showContent([message("正在识别截图文字与排版区块…")], anchor: ticket.anchor,
                        selectionScreenRect: ticket.selectionScreenRect)
        case .failure(.ocr(let ticket, let error)):
            showContent([message(ocrErrorMessage ?? errorMessage(error)), row([
                TranslationAction("重试", symbol: "arrow.clockwise") { [weak self] in
                    guard let self, let next = self.state.retryOCR(id: ticket.id) else { return }
                    self.startOCR(next)
                }, spacer(), TranslationAction("设置", symbol: "gearshape") { [weak self] in self?.coordinator.showSettings() }
            ])], anchor: ticket.anchor, selectionScreenRect: ticket.selectionScreenRect, title: "识别未完成")
        }
    }

    private func renderStructuredScreenshotReady(ticket: TranslationTicket, result: TranslationResponse, captureID: UUID) {
        let mode = coordinator.screenshotTranslationMode
        let cardWidth = mode == .splitCards ? TranslationStyle.splitCardWidth : TranslationStyle.cardWidth
        let contentWidth = cardWidth - TranslationStyle.padding * 2

        let switcher = TranslationModeSwitch(selected: mode) { [weak self] newMode in
            guard let self else { return }
            self.coordinator.screenshotTranslationMode = newMode
            self.coordinator.captureController.setTranslationHoldPeekOriginal(captureID: captureID, holding: false)
            self.syncCaptureOverlay()
            self.render()
        }

        let copyAll = TranslationAction("复制全部", symbol: "doc.on.doc")
        copyAll.onAction = { [weak self, weak copyAll] in self?.copyString(result.text, button: copyAll) }

        let integrityNote = result.completion == .truncated ? "译文可能不完整 · "
            : result.completion == .unknown ? "完整性未确认 · "
            : ""
        let exportNote = label(integrityNote + "复制或保存截图不会带入译文", size: 11, secondary: true)

        if mode == .inPlaceOverlay {
            let holdButton = TranslationHoldButton("按住看原图 ⌥") { [weak self] holding in
                self?.coordinator.captureController.setTranslationHoldPeekOriginal(captureID: captureID, holding: holding)
            }
            let controls = row([targetPickerControl(ticket.snapshot), spacer(), holdButton], width: contentWidth)
            let currentIdx = activeBlockIndex ?? result.blocks[0].index
            let focusBlock = result.blocks.first(where: { $0.index == currentIdx }) ?? result.blocks[0]
            let inspector = TranslationBlockCardView(block: focusBlock, width: contentWidth, showFullSource: true) { [weak self] value, btn in
                self?.copyString(value, button: btn)
            }
            self.inspectorCard = inspector
            let tip = message("已就地贴合 \(result.blocks.count) 处区块；在原图悬停或点击区块可在此对照原文。", size: 11.5, secondary: true, width: contentWidth)
            showContent(
                [controls, inspector, tip, row([exportNote, spacer(), copyAll], width: contentWidth)],
                anchor: ticket.snapshot.anchor,
                selectionScreenRect: ticket.snapshot.selectionScreenRect,
                title: "截图译文",
                cardWidth: cardWidth,
                headerAccessory: switcher
            )
        } else {
            let countBadge = label("共 \(result.blocks.count) 处 · 悬停双向高亮", size: 11.5, secondary: true)
            let controls = row([targetPickerControl(ticket.snapshot), spacer(), countBadge], width: contentWidth)

            var cards: [NSView] = []
            for block in result.blocks {
                let card = TranslationBlockCardView(block: block, width: contentWidth) { [weak self] value, btn in
                    self?.copyString(value, button: btn)
                }
                card.isHighlighted = (block.index == activeBlockIndex)
                card.onHoverChanged = { [weak self] entered in
                    self?.panelHoveredBlock(entered ? block.index : nil)
                }
                card.onSelect = { [weak self] in
                    self?.panelSelectedBlock(block.index)
                }
                blockCards[block.index] = card
                cards.append(card)
            }

            let listStack = stack(cards, horizontal: false, spacing: 8)
            listStack.translatesAutoresizingMaskIntoConstraints = false
            let doc = FlippedDocumentView(frame: .zero)
            doc.translatesAutoresizingMaskIntoConstraints = false
            doc.addSubview(listStack)
            NSLayoutConstraint.activate([
                listStack.topAnchor.constraint(equalTo: doc.topAnchor),
                listStack.leadingAnchor.constraint(equalTo: doc.leadingAnchor),
                listStack.trailingAnchor.constraint(equalTo: doc.trailingAnchor),
                listStack.bottomAnchor.constraint(equalTo: doc.bottomAnchor),
                doc.widthAnchor.constraint(equalToConstant: contentWidth)
            ])
            doc.layoutSubtreeIfNeeded()
            let naturalHeight = ceil(listStack.fittingSize.height)
            let scrollHeight = max(72, min(336, naturalHeight))
            doc.frame = CGRect(x: 0, y: 0, width: contentWidth, height: max(scrollHeight, naturalHeight))

            let scroll = NSScrollView(frame: CGRect(x: 0, y: 0, width: contentWidth, height: scrollHeight))
            scroll.documentView = doc
            scroll.hasVerticalScroller = true
            scroll.scrollerStyle = .overlay
            scroll.autohidesScrollers = true
            scroll.drawsBackground = false
            scroll.borderType = .noBorder
            scroll.contentView.drawsBackground = false
            scroll.heightAnchor.constraint(equalToConstant: scrollHeight).isActive = true
            scroll.widthAnchor.constraint(equalToConstant: contentWidth).isActive = true
            self.splitScrollView = scroll

            showContent(
                [controls, scroll, row([exportNote, spacer(), copyAll], width: contentWidth)],
                anchor: ticket.snapshot.anchor,
                selectionScreenRect: ticket.snapshot.selectionScreenRect,
                title: "截图译文",
                cardWidth: cardWidth,
                headerAccessory: switcher
            )
            scroll.contentView.scroll(to: .zero)
            scroll.reflectScrolledClipView(scroll.contentView)
        }
    }

    private func targetPickerControl(_ snapshot: TranslationSnapshot) -> NSView {
        let picker = NSPopUpButton(frame: .zero, pullsDown: false)
        picker.controlSize = .small; picker.isBordered = false
        picker.font = .systemFont(ofSize: 12, weight: .medium)
        picker.addItems(withTitles: TargetLanguage.allCases.map(\.title))
        picker.selectItem(at: TargetLanguage.allCases.firstIndex(of: coordinator.translationTarget) ?? 0)
        picker.setAccessibilityLabel("目标语言，原文自动识别")
        picker.target = self; picker.action = #selector(targetChanged(_:))
        picker.identifier = NSUserInterfaceItemIdentifier(snapshot.id.uuidString)
        return stack([label("译为", size: 12), picker], horizontal: true, spacing: 4)
    }

    private func targetPicker(_ snapshot: TranslationSnapshot) -> NSView {
        row([targetPickerControl(snapshot), spacer()])
    }

    @objc private func targetChanged(_ sender: NSPopUpButton) {
        guard let id = sender.identifier.flatMap({ UUID(uuidString: $0.rawValue) }),
              TargetLanguage.allCases.indices.contains(sender.indexOfSelectedItem) else { return }
        coordinator.translationTarget = TargetLanguage.allCases[sender.indexOfSelectedItem]
        let changeID = UUID(); targetChangeID = changeID
        let target = coordinator.translationTarget
        network?.cancel()
        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let service = try await self.coordinator.settings.configuredService()
                guard self.targetChangeID == changeID else { return }
                guard let ticket = self.state.changeTarget(snapshotID: id, settingsRevision: service.settingsRevision,
                                                          target: target) else { return }
                self.launch(ticket, service: service)
            } catch { self.coordinator.status = errorMessage(error) }
        }
    }

    private func message(_ value: String, size: CGFloat = 13, secondary: Bool = false,
                         width: CGFloat = TranslationStyle.textWidth) -> NSTextField {
        let field = label(value, size: size, secondary: secondary)
        field.preferredMaxLayoutWidth = width
        field.widthAnchor.constraint(equalToConstant: width).isActive = true
        return field
    }

    private func spacer() -> NSView {
        let view = NSView()
        view.setContentHuggingPriority(.defaultLow, for: .horizontal)
        view.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return view
    }

    private func row(_ views: [NSView], width: CGFloat = TranslationStyle.textWidth) -> NSStackView {
        let view = stack(views, horizontal: true, spacing: 8)
        view.widthAnchor.constraint(equalToConstant: width).isActive = true
        return view
    }

    private func preferredPanelOrigin(panelSize: NSSize, anchor: CGPoint, selectionScreenRect: CGRect?,
                                      visibleBounds bounds: CGRect, compact: Bool) -> CGPoint {
        func clamp(_ point: CGPoint) -> CGPoint {
            CGPoint(
                x: max(bounds.minX, min(point.x, bounds.maxX - panelSize.width)),
                y: max(bounds.minY, min(point.y, bounds.maxY - panelSize.height))
            )
        }
        if !compact, let manual = manualPanelOrigin {
            return clamp(manual)
        }
        if !compact, let sel = selectionScreenRect {
            let gap: CGFloat = 14
            if sel.maxX + gap + panelSize.width <= bounds.maxX {
                return clamp(CGPoint(x: sel.maxX + gap, y: sel.maxY - panelSize.height))
            }
            if sel.minX - gap - panelSize.width >= bounds.minX {
                return clamp(CGPoint(x: sel.minX - gap - panelSize.width, y: sel.maxY - panelSize.height))
            }
            if sel.minY - gap - panelSize.height >= bounds.minY {
                return clamp(CGPoint(x: sel.maxX - panelSize.width, y: sel.minY - gap - panelSize.height))
            }
            if sel.maxY + gap + panelSize.height <= bounds.maxY {
                return clamp(CGPoint(x: sel.maxX - panelSize.width, y: sel.maxY + gap))
            }
            return clamp(CGPoint(x: bounds.maxX - panelSize.width - 16, y: bounds.minY + 64))
        }
        return clamp(CGPoint(x: anchor.x + 12, y: anchor.y - panelSize.height - 12))
    }

    private func showContent(_ views: [NSView], anchor: CGPoint, selectionScreenRect: CGRect? = nil,
                             compact: Bool = false, title: String = "翻译",
                             cardWidth: CGFloat = TranslationStyle.cardWidth,
                             headerAccessory: NSView? = nil) {
        let contentWidth = cardWidth - TranslationStyle.padding * 2
        let heading = label(title, size: 12)
        heading.font = .systemFont(ofSize: 12, weight: .medium)
        let close = TranslationAction("", symbol: "xmark", style: .icon) { [weak self] in self?.close() }
        close.toolTip = "关闭翻译"; close.setAccessibilityLabel("关闭翻译")
        var headerItems: [NSView] = [heading, spacer()]
        if let headerAccessory { headerItems.append(headerAccessory) }
        headerItems.append(close)
        let root = stack(compact ? views : [row(headerItems, width: contentWidth)] + views, spacing: 12)
        root.edgeInsets = compact ? .init() : NSEdgeInsets(top: 14, left: TranslationStyle.padding, bottom: 14, right: TranslationStyle.padding)
        let width: CGFloat = compact ? TranslationStyle.triggerSize.width : cardWidth
        root.widthAnchor.constraint(equalToConstant: width).isActive = true
        let bubble = TranslationSurface(content: root, radius: compact ? TranslationStyle.triggerSize.height/2 : TranslationStyle.cardRadius)
        isPositioningPanel = true
        panel.contentView = bubble
        panel.layoutIfNeeded()
        let size = root.fittingSize
        let panelHeight = max(compact ? TranslationStyle.triggerSize.height : 80, ceil(size.height))
        panel.setContentSize(NSSize(width: width, height: panelHeight))
        bubble.layoutSubtreeIfNeeded()
        panel.invalidateShadow()
        let probePoint = selectionScreenRect.map { CGPoint(x: $0.midX, y: $0.midY) } ?? anchor
        let screen = NSScreen.screens.first { NSMouseInRect(probePoint, $0.frame, false) } ?? NSScreen.main
        let bounds = screen?.visibleFrame ?? CGRect(x: 0, y: 0, width: 1024, height: 768)
        let origin = preferredPanelOrigin(panelSize: NSSize(width: width, height: panelHeight),
                                          anchor: anchor, selectionScreenRect: selectionScreenRect,
                                          visibleBounds: bounds, compact: compact)
        panel.setFrameOrigin(origin)
        isPositioningPanel = false
        installDismissMonitors()
        if case .screenshot? = state.currentOrigin { panel.makeKeyAndOrderFront(nil) }
        else { panel.orderFrontRegardless() }
        #if DEBUG
        if let directory = fixtureExportDirectory {
            let name: String
            switch state.phase {
            case .button: name = "trigger"
            case .ready: name = "result"
            case .loading: name = "loading"
            default: name = "other"
            }
            Task { @MainActor [weak self, weak bubble] in
                await Task.yield()
                guard let self, let bubble, self.panel.contentView === bubble,
                      let bitmap = bubble.bitmapImageRepForCachingDisplay(in: bubble.bounds) else { return }
                bubble.cacheDisplay(in: bubble.bounds, to: bitmap)
                if let png = bitmap.representation(using: .png, properties: [:]) {
                    try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                    try? png.write(to: directory.appendingPathComponent(name+".png"), options: .atomic)
                }
            }
        }
        #endif
    }
}
