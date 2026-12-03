import AppKit

@MainActor
private final class EditorNativeWindow: NSWindow {
    var handleStyleEvent: (NSEvent) -> Bool = { _ in false }
    override func sendEvent(_ event: NSEvent) {
        if [.rightMouseDown, .rightMouseUp].contains(event.type), handleStyleEvent(event) { return }
        super.sendEvent(event)
    }
}

@MainActor
private final class StyleSlider: NSSlider {
    var beginAdjustment: () -> Void = {}
    var endAdjustment: () -> Void = {}
    override func mouseDown(with event: NSEvent) {
        beginAdjustment(); defer { endAdjustment() }
        super.mouseDown(with: event)
    }
}

@MainActor
final class EditorWindow: NSWindowController, NSWindowDelegate, NSToolbarDelegate, NSMenuItemValidation {
    let canvas: EditorCanvas
    var closed: () -> Void = {}
    var copyOverride: (() -> Void)?
    var doneOverride: (() -> Void)?
    var shouldClose: () -> Bool = { true }
    var videoContent: NSView?
    var onRefresh: () -> Void = {}

    private var stylePopover: NSPopover?
    var isStylePopoverShown: Bool { stylePopover?.isShown == true }
    private var toolButtons: [DrawingTool: NSButton] = [:]
    private var toolMenuItems: [DrawingTool: NSMenuItem] = [:]
    private var itemViews: [String: NSView] = [:]
    private var didFitImage = false
    private var undoButton: NSButton!
    private var redoButton: NSButton!
    private let preferences: EditorPreferences
    private let titleKey: UIString?
    var isScreenshot: Bool { titleKey == .screenshot }
    let clipboardIdentifier = UUID()
    private let toolbarLabels = Dictionary(uniqueKeysWithValues: ToolbarItem.allCases.map { ($0.rawValue, $0.labelKey) })
    private var restoringPosition = true
    private var expandedFrame: NSRect?
    private var expandedMinimumSize = NSSize.zero
    private var compactPreview: CompactPreview?
    private var isCompact: Bool { expandedFrame != nil }
    private var compactLabel: UIString { isCompact ? .expandEditor : .compactView }

    init(image: CGImage, title: String, titleKey: UIString? = nil, preferences: EditorPreferences = EditorPreferences(), pasteboard: NSPasteboard = .general) {
        self.preferences = preferences; self.titleKey = titleKey
        canvas = EditorCanvas(document: EditorDocument(image: image), pasteboard: pasteboard, preferences: preferences)
        let window = EditorNativeWindow(contentRect: .zero, styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        super.init(window: window)
        canvas.tool = preferences.tool; canvas.color = preferences.color
        window.title = title; window.titlebarAppearsTransparent = true; window.toolbarStyle = .unified
        window.isReleasedWhenClosed = false; window.delegate = self; window.contentView = canvas
        for tool in [DrawingTool.select, .rectangle, .ellipse, .arrow, .pen, .text, .mosaic, .crop] {
            let button = icon(tool.symbol, tool.label, #selector(chooseTool(_:)))
            button.identifier = .init(tool.rawValue)
            button.setButtonType(.pushOnPushOff)
            button.isBordered = false
            // Indicate selection with the symbol tint, without a native bezel or custom frame.
            (button.cell as? NSButtonCell)?.showsStateBy = []
            (button.cell as? NSButtonCell)?.highlightsBy = []
            button.setAccessibilityRole(.radioButton)
            toolButtons[tool] = button
        }
        // Titlebar toolbar views can intercept right clicks before NSButton receives them.
        window.handleStyleEvent = { [weak self] event in
            guard let self else { return false }
            for tool in [DrawingTool.rectangle, .ellipse, .arrow, .pen, .text] {
                guard let button = self.toolButtons[tool], button.window === event.window,
                      !button.isHiddenOrHasHiddenAncestor,
                      button.bounds.contains(button.convert(event.locationInWindow, from: nil)) else { continue }
                if event.type == .rightMouseUp {
                    self.chooseTool(button)
                    self.showStyle(for: tool, relativeTo: button)
                }
                return true
            }
            return false
        }
        let well = NSColorWell(); well.colorWellStyle = .minimal; well.color = canvas.color
        well.target = self; well.action = #selector(chooseColor(_:)); well.setAccessibilityLabel(localized(.annotationColor))
        NSLayoutConstraint.activate([well.widthAnchor.constraint(equalToConstant: 24), well.heightAnchor.constraint(equalToConstant: 24)])
        undoButton = icon("arrow.uturn.backward", localized(.undo), #selector(undo)); redoButton = icon("arrow.uturn.forward", localized(.redo), #selector(redo))
        let done = icon("checkmark.circle.fill", localized(.done), #selector(done))
        let completionSymbol = NSImage.SymbolConfiguration(pointSize: 22, weight: .regular)
            .applying(.init(paletteColors: [.white, .systemGreen]))
        done.image = NSImage(systemSymbolName: "checkmark.circle.fill", accessibilityDescription: localized(.done))?
            .withSymbolConfiguration(completionSymbol)
        done.image?.isTemplate = false
        done.contentTintColor = nil; done.imagePosition = .imageOnly
        done.keyEquivalent = "\r"; done.keyEquivalentModifierMask = []
        done.toolTip = localized(.copyAndClose)
        itemViews = Dictionary(uniqueKeysWithValues: toolButtons.map { ($0.key.rawValue.lowercased(), $0.value as NSView) })
        itemViews.merge(["color": well, "undo": undoButton!, "redo": redoButton!,
                         "rotate": icon("rotate.left", localized(.rotateImage), #selector(rotateImage)),
                         "copy": icon("doc.on.doc", localized(.copyImage), #selector(copyImage)),
                         "discard": icon("trash", localized(.discard), #selector(discard)), "done": done,
                         "compact": icon("pip.enter", localized(.compactView), #selector(toggleCompact))]) { _, new in new }
        // AppKit synchronizes toolbar families even without autosaving. Each window
        // needs its own family so a compact editor cannot collapse another editor.
        let toolbar = NSToolbar(identifier: .init("SicGo.Editor.\(UUID().uuidString)"))
        toolbar.displayMode = .iconOnly; toolbar.delegate = self
        // The app preference is the single source of truth for toolbar ordering.
        toolbar.autosavesConfiguration = false; window.toolbar = toolbar
        canvas.onChange = { [weak self] in self?.refresh() }
        canvas.onCopy = { [weak self] in self?.copyImage() }
        refresh()
        if let point = preferences.windowTopLeft, let screen = rememberedScreen {
            window.setFrameTopLeftPoint(EditorPreferences.visibleTopLeft(point, windowSize: window.frame.size, screen: screen.visibleFrame))
        } else { window.center() }
        restoringPosition = false; window.makeFirstResponder(canvas)
    }
    override func showWindow(_ sender: Any?) {
        guard let window else { return }
        window.collectionBehavior.formUnion([.moveToActiveSpace, .fullScreenAuxiliary])
        super.showWindow(sender)
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(sender)
        window.orderFrontRegardless()
    }
    required init?(coder: NSCoder) { fatalError() }
    private var rememberedScreen: NSScreen? {
        if let point = preferences.windowTopLeft,
           let screen = NSScreen.screens.first(where: { $0.visibleFrame.insetBy(dx: -1, dy: -1).contains(point) }) { return screen }
        return NSScreen.main
    }
    private func icon(_ symbol: String, _ label: String, _ action: Selector) -> NSButton {
        let image = NSImage(systemSymbolName: symbol, accessibilityDescription: label)!
        let button = NSButton(image: image, target: self, action: action)
        button.image = button.image?.withSymbolConfiguration(.init(pointSize: 18, weight: .regular))
        button.bezelStyle = .recessed; button.showsBorderOnlyWhileMouseInside = true
        button.isBordered = false
        button.contentTintColor = .secondaryLabelColor
        button.toolTip = label; button.setAccessibilityLabel(label)
        NSLayoutConstraint.activate([button.widthAnchor.constraint(equalToConstant: 32), button.heightAnchor.constraint(equalToConstant: 32)])
        return button
    }
    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] { toolbarDefaultItemIdentifiers(toolbar) }
    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        if isCompact { return [.init("compact"), .flexibleSpace, .init("done")] }
        return [.init("compact"), .flexibleSpace] + preferences.toolbarOrder.map { NSToolbarItem.Identifier($0.rawValue) }
    }
    func toolbar(_ toolbar: NSToolbar, itemForItemIdentifier id: NSToolbarItem.Identifier, willBeInsertedIntoToolbar: Bool) -> NSToolbarItem? {
        guard let view = itemViews[id.rawValue] else { return nil }
        let item = NSToolbarItem(itemIdentifier: id)
        // Keep the color well's compact style instead of the toolbar's automatic bezel.
        item.view = view is NSColorWell ? NSStackView(views: [view]) : view
        item.label = id.rawValue == "compact" ? localized(compactLabel) : toolbarLabels[id.rawValue].map { localized($0) } ?? id.rawValue
        item.paletteLabel = item.label
        // Every item has a native overflow action, even after it is reordered.
        let menuItem = NSMenuItem(title: item.label, action: nil, keyEquivalent: "")
        if let button = view as? NSButton {
            menuItem.target = self; menuItem.action = button.action; menuItem.image = button.image
            if let value = button.identifier?.rawValue, let tool = DrawingTool(rawValue: value) {
                menuItem.representedObject = value; toolMenuItems[tool] = menuItem
            }
        } else if view is NSColorWell {
            menuItem.target = self; menuItem.action = #selector(showColor)
        }
        item.menuFormRepresentation = menuItem
        if ToolbarItem(rawValue: id.rawValue)?.tool != nil { item.visibilityPriority = .high }
        if id.rawValue == "done" || id.rawValue == "compact" { item.visibilityPriority = .user }
        return item
    }
    func updateLocalization() {
        if let titleKey { window?.title = localized(titleKey) }
        canvas.updateLocalization()
        for (tool, button) in toolButtons { button.toolTip = tool.label; button.setAccessibilityLabel(tool.label) }
        for (id, key) in toolbarLabels {
            guard let view = itemViews[id] else { continue }
            let label = localized(key); view.toolTip = label; view.setAccessibilityLabel(label)
        }
        itemViews["color"]?.setAccessibilityLabel(localized(.annotationColor))
        itemViews["done"]?.toolTip = localized(.copyAndClose)
        updateCompactButton()
        compactPreview?.setAccessibilityLabel(localized(.compactPreview))
        undoButton.toolTip = localized(.undo); undoButton.setAccessibilityLabel(localized(.undo))
        redoButton.toolTip = localized(.redo); redoButton.setAccessibilityLabel(localized(.redo))
        for item in window?.toolbar?.items ?? [] {
            if let key = toolbarLabels[item.itemIdentifier.rawValue] {
                item.label = localized(key); item.paletteLabel = item.label; item.menuFormRepresentation?.title = item.label
            }
        }
    }
    func useVideoLabels() {
        itemViews["copy"]?.toolTip = "导出并复制视频"
        itemViews["copy"]?.setAccessibilityLabel("导出并复制视频")
        itemViews["rotate"]?.toolTip = "旋转视频"
        itemViews["rotate"]?.setAccessibilityLabel("旋转视频")
        for item in window?.toolbar?.items ?? [] {
            if item.itemIdentifier.rawValue == "copy" { item.label = "导出并复制视频"; item.menuFormRepresentation?.title = item.label }
            if item.itemIdentifier.rawValue == "rotate" { item.label = "旋转视频"; item.menuFormRepresentation?.title = item.label }
        }
    }
    func applyToolbarOrder() {
        guard let toolbar = window?.toolbar else { return }
        let order = toolbarDefaultItemIdentifiers(toolbar)
        guard toolbar.items.map(\.itemIdentifier) != order else { return }
        for index in toolbar.items.indices.reversed() { toolbar.removeItem(at: index) }
        toolMenuItems.removeAll()
        for (index, id) in order.enumerated() { toolbar.insertItem(withItemIdentifier: id, at: index) }
        refresh()
        if videoContent != nil { useVideoLabels() }
    }
    private func refresh() {
        onRefresh()
        compactPreview?.needsDisplay = true
        undoButton?.isEnabled = canvas.document.canUndo; redoButton?.isEnabled = canvas.document.canRedo
        for (tool, button) in toolButtons {
            button.state = tool == canvas.tool ? .on : .off
            button.contentTintColor = button.state == .on ? .controlAccentColor : .secondaryLabelColor
            button.setAccessibilityValue(tool == canvas.tool ? 1 : 0)
            toolMenuItems[tool]?.state = button.state
        }
        guard !didFitImage, let window else { return }
        let image = canvas.document.size
        let screen = (restoringPosition ? rememberedScreen : window.screen ?? NSScreen.main)?.visibleFrame.size ?? CGSize(width: 1440, height: 900)
        let factor = min(1, screen.width * 0.82 / image.width, max(100, screen.height - 100) / image.height)
        let minimum = min(factor, 380 / image.width, 220 / image.height)
        // Reserve room for the native window controls and the two essential actions.
        window.contentMinSize = CGSize(width: max(280, image.width * minimum), height: max(80, image.height * minimum))
        window.setContentSize(CGSize(width: max(280, image.width * factor), height: max(80, image.height * factor)))
        didFitImage = true
    }
    private func updateCompactButton() {
        guard let button = itemViews["compact"] as? NSButton else { return }
        let label = localized(compactLabel)
        button.image = NSImage(systemSymbolName: isCompact ? "pip.exit" : "pip.enter", accessibilityDescription: label)?
            .withSymbolConfiguration(.init(pointSize: 18, weight: .regular))
        button.toolTip = label; button.setAccessibilityLabel(label)
        for item in window?.toolbar?.items ?? [] where item.itemIdentifier.rawValue == "compact" {
            item.label = label; item.paletteLabel = label
            item.menuFormRepresentation?.title = label; item.menuFormRepresentation?.image = button.image
        }
    }
    func expandForVideoEditing() { if isCompact { toggleCompact() } }
    @objc private func toggleCompact() {
        guard let window, !window.styleMask.contains(.fullScreen) else { return }
        canvas.finishText(); canvas.releaseCursor(); window.makeFirstResponder(nil)
        restoringPosition = true
        defer { restoringPosition = false; rememberPosition() }
        if var frame = expandedFrame {
            expandedFrame = nil
            window.contentView = videoContent ?? canvas; compactPreview = nil
            window.level = .normal; window.styleMask.insert(.resizable); window.titleVisibility = .visible
            window.contentMinSize = expandedMinimumSize
            applyToolbarOrder()
            if let screen = NSScreen.screens.first(where: { $0.visibleFrame.intersects(frame) }) ?? window.screen ?? NSScreen.main {
                frame.size.width = min(frame.width, screen.visibleFrame.width)
                frame.size.height = min(frame.height, screen.visibleFrame.height)
                let topLeft = EditorPreferences.visibleTopLeft(CGPoint(x: frame.minX, y: frame.maxY), windowSize: frame.size, screen: screen.visibleFrame)
                frame.origin = CGPoint(x: topLeft.x, y: topLeft.y - frame.height)
            }
            window.setFrame(frame, display: true); window.makeFirstResponder(canvas)
        } else {
            expandedFrame = window.frame; expandedMinimumSize = window.contentMinSize
            let topLeft = CGPoint(x: window.frame.minX, y: window.frame.maxY)
            let preview = CompactPreview(document: canvas.document)
            preview.expand = { [weak self] in self?.toggleCompact() }
            compactPreview = preview; window.contentView = preview
            window.level = .floating; window.styleMask.remove(.resizable); window.titleVisibility = .hidden
            window.contentMinSize = NSSize(width: 320, height: 80)
            applyToolbarOrder(); window.toolbar?.isVisible = true
            window.setContentSize(NSSize(width: 320, height: min(240, max(80, 320 * canvas.document.size.height / canvas.document.size.width))))
            if let screen = window.screen ?? NSScreen.main {
                window.setFrameTopLeftPoint(EditorPreferences.visibleTopLeft(topLeft, windowSize: window.frame.size, screen: screen.visibleFrame))
            }
            window.makeFirstResponder(preview)
        }
        updateCompactButton()
    }
    @objc private func chooseTool(_ sender: Any) {
        let value = (sender as? NSButton)?.identifier?.rawValue ?? (sender as? NSMenuItem)?.representedObject as? String
        guard let value, let tool = DrawingTool(rawValue: value) else { return }
        let selected = canvas.styleAnnotation.flatMap { $0.tool == tool ? $0.id : nil }
        if canvas.tool != tool { canvas.tool = tool; canvas.selectAnnotation(selected) }
        preferences.tool = tool; refresh(); window?.makeFirstResponder(canvas)
        stylePopover?.close()
    }
    private func showStyle(for tool: DrawingTool, relativeTo button: NSButton) {
        let selected = canvas.styleAnnotation
        let chinese = preferences.language == .simplifiedChinese
        let stack = NSStackView(); stack.orientation = .vertical; stack.spacing = 10
        stack.edgeInsets = NSEdgeInsets(top: 12, left: 12, bottom: 12, right: 12)
        func row(images: [NSImage], labels: [String], selected: Int, action: Selector) {
            let control = NSSegmentedControl(images: images, trackingMode: .selectOne, target: self, action: action)
            control.segmentStyle = .rounded
            for i in images.indices { control.setWidth(40, forSegment: i); control.setToolTip(labels[i], forSegment: i) }
            control.selectedSegment = selected
            control.setAccessibilityLabel(labels.joined(separator: ", "))
            stack.addArrangedSubview(control)
        }
        if [.rectangle, .ellipse].contains(tool) {
            let symbol = tool == .rectangle ? "rectangle" : "circle"
            let labels = chinese ? ["空心", "实心"] : ["Outline", "Filled"]
            row(images: [symbol, symbol + ".fill"].enumerated().map {
                NSImage(systemSymbolName: $0.element, accessibilityDescription: labels[$0.offset])!
            }, labels: labels, selected: (selected?.filled ?? preferences.filled) ? 1 : 0, action: #selector(changeFill(_:)))
        }
        if [.arrow, .pen, .text].contains(tool) {
            let text = tool == .text
            let value = text
                ? selected.map { $0.fontSize * $0.frame.height / max(1, $0.textLayout.height) } ?? preferences.fontSize
                : selected?.strokeWidth ?? preferences.strokeWidth
            let slider = StyleSlider(value: value, minValue: text ? 12 : 1, maxValue: text ? 96 : 12,
                target: self, action: text ? #selector(changeFontSize(_:)) : #selector(changeStrokeWidth(_:)))
            slider.isContinuous = true
            slider.setAccessibilityLabel(chinese ? (text ? "字号" : "粗细") : (text ? "Text size" : "Stroke width"))
            slider.beginAdjustment = { [weak self] in self?.canvas.beginStyleAdjustment() }
            slider.endAdjustment = { [weak self] in self?.canvas.endStyleAdjustment() }
            slider.widthAnchor.constraint(equalToConstant: 180).isActive = true
            stack.addArrangedSubview(slider)
        }
        let controller = NSViewController(); controller.view = stack
        stack.setFrameSize(stack.fittingSize)
        let popover = NSPopover(); popover.behavior = .transient; popover.contentViewController = controller
        popover.contentSize = stack.fittingSize
        stylePopover = popover
        popover.show(relativeTo: button.bounds, of: button, preferredEdge: button.isFlipped ? .maxY : .minY)
    }
    @objc private func changeFill(_ sender: NSSegmentedControl) { canvas.changeStyle(filled: sender.selectedSegment == 1) }
    @objc private func changeStrokeWidth(_ sender: NSSlider) { canvas.changeStyle(width: sender.doubleValue) }
    @objc private func changeFontSize(_ sender: NSSlider) { canvas.changeStyle(fontSize: sender.doubleValue) }
    @objc private func showColor() { (itemViews["color"] as? NSColorWell)?.activate(true) }
    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        if menuItem.action == #selector(undo) { return canvas.document.canUndo }
        if menuItem.action == #selector(redo) { return canvas.document.canRedo }
        return true
    }
    @objc private func chooseColor(_ sender: NSColorWell) { canvas.changeColor(sender.color); preferences.color = sender.color }
    @objc private func undo() { canvas.undo() }
    @objc private func redo() { canvas.redo() }
    @objc private func rotateImage() { canvas.rotateImage() }
    private func writeClipboard() -> Bool {
        canvas.finishText()
        guard let image = Drawing.render(canvas.document.state.image, marks: canvas.document.state.marks) else { return false }
        let bitmap = NSBitmapImageRep(cgImage: image)
        guard let png = bitmap.representation(using: .png, properties: [:]) else { return false }
        if isScreenshot {
            let identifier = clipboardIdentifier
            return ScreenshotClipboard.write(png: png, tiff: bitmap.tiffRepresentation, owner: identifier, to: canvas.pasteboard) { [weak self] in
                DispatchQueue.main.async { self?.finishAfterPaste(identifier) }
            }
        }
        let item = NSPasteboardItem(); item.setData(png, forType: .png)
        if let tiff = bitmap.tiffRepresentation { item.setData(tiff, forType: .tiff) }
        canvas.pasteboard.clearContents()
        return canvas.pasteboard.writeObjects([item])
    }
    @discardableResult
    func copyImageKeepingOpen() -> Bool {
        guard writeClipboard() else {
            let alert = NSAlert(); alert.messageText = localized(.copyFailed)
            alert.addButton(withTitle: localized(.ok)); alert.runModal()
            return false
        }
        return true
    }
    @objc func copyImage() {
        if let copyOverride { canvas.finishText(); copyOverride(); return }
        copyImageKeepingOpen()
    }
    func finishAfterPaste(_ identifier: UUID) {
        guard isScreenshot, identifier == clipboardIdentifier,
              ScreenshotClipboard.owner(in: canvas.pasteboard) == identifier else { return }
        window?.close()
    }
    @objc private func done() {
        if canvas.isEditingText { canvas.finishText(); return }
        if let doneOverride { doneOverride(); return }
        if writeClipboard() { window?.close() }
    }
    func windowShouldClose(_ sender: NSWindow) -> Bool { shouldClose() }
    @objc private func discard() { window?.close() }
    func windowDidMove(_ notification: Notification) { rememberPosition() }
    func windowDidEndLiveResize(_ notification: Notification) { rememberPosition() }
    private func rememberPosition() {
        guard !restoringPosition, !isCompact, let window, window.isVisible, !window.styleMask.contains(.fullScreen) else { return }
        preferences.windowTopLeft = CGPoint(x: window.frame.minX, y: window.frame.maxY)
    }
    func windowDidResignKey(_ notification: Notification) { canvas.finishText(restoreFocus: false); canvas.releaseCursor() }
    func windowDidEnterFullScreen(_ notification: Notification) { (itemViews["compact"] as? NSButton)?.isEnabled = false }
    func windowDidExitFullScreen(_ notification: Notification) { (itemViews["compact"] as? NSButton)?.isEnabled = true }
    func windowWillClose(_ notification: Notification) { canvas.releaseCursor(); closed() }
}

/// Shares the editor's image and marks; compact mode never flattens or resizes the document.
@MainActor
private final class CompactPreview: NSView {
    private let document: EditorDocument
    var expand: () -> Void = {}
    init(document: EditorDocument) {
        self.document = document; super.init(frame: .zero)
        setAccessibilityElement(true); setAccessibilityRole(.image)
        setAccessibilityLabel(localized(.compactPreview))
    }
    required init?(coder: NSCoder) { fatalError() }
    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func draw(_ dirtyRect: NSRect) {
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        NSColor.controlBackgroundColor.setFill(); bounds.fill()
        let scale = min(bounds.width / document.size.width, bounds.height / document.size.height)
        context.saveGState(); defer { context.restoreGState() }
        context.translateBy(x: (bounds.width - document.size.width * scale) / 2, y: (bounds.height - document.size.height * scale) / 2)
        context.scaleBy(x: scale, y: scale); context.interpolationQuality = .high
        Drawing.scene(document.state.image, marks: document.visibleMarks, in: context)
    }
    override func resetCursorRects() { addCursorRect(bounds, cursor: .openHand) }
    override func mouseDown(with event: NSEvent) {
        if event.clickCount == 2 { expand() } else { window?.performDrag(with: event) }
    }
    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 { expand() } else { super.keyDown(with: event) }
    }
}
