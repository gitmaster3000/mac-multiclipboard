import AppKit
import SwiftUI

/// Floating panel that can take key focus while the app stays an accessory.
final class ClipPickerPanel: NSPanel {
    override var canBecomeKey: Bool { true }
}

/// Preview panel that shows an image beside the picker without stealing key
/// focus, so the picker does not dismiss while the preview is up.
final class ImagePreviewPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

@MainActor
final class ClipPickerPanelController: NSObject, NSWindowDelegate {
    private let viewModel: ClipPickerViewModel
    private let promptViewModel: PromptLibraryViewModel?
    private var panel: ClipPickerPanel?
    private var previewPanel: ImagePreviewPanel?
    private var previousApplication: NSRunningApplication?
    private var lastExternalApplication: NSRunningApplication?
    private var activationPolicy: PickerActivationPolicy?
    private var keyMonitor: Any?
    private var activationObserver: NSObjectProtocol?

    init(viewModel: ClipPickerViewModel, promptViewModel: PromptLibraryViewModel? = nil) {
        self.viewModel = viewModel
        self.promptViewModel = promptViewModel
        super.init()
        viewModel.onDismiss = { [weak self] in self?.hide() }
        viewModel.onPreviewImage = { [weak self] data in self?.showPreview(data) }
        viewModel.onHidePreview = { [weak self] in self?.hidePreview() }
        lastExternalApplication = NSWorkspace.shared.frontmostApplication
        activationObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            MainActor.assumeIsolated {
                guard let app, app != .current else { return }
                self?.lastExternalApplication = app
            }
        }
    }

    var isVisible: Bool {
        panel?.isVisible == true
    }

    func historyDidChange() {
        viewModel.reload()
    }

    func setDeleteAllHandler(_ handler: @escaping () -> Void) {
        viewModel.onDeleteAll = handler
    }

    func toggle() {
        isVisible ? hide() : show()
    }

    func show() {
        // Reopening before focus has left this app would otherwise record the
        // picker itself as the paste target, and the paste would go nowhere.
        let frontmost = NSWorkspace.shared.frontmostApplication
        let appWasFrontmost = frontmost == .current
        previousApplication = appWasFrontmost ? lastExternalApplication : frontmost
        SystemClipPaster.pasteTarget = previousApplication
        activationPolicy = PickerActivationPolicy.forPresentation(
            appWasFrontmost: appWasFrontmost,
            hasTarget: previousApplication != nil
        )
        viewModel.prepareForPresentation()
        promptViewModel?.prepareForPresentation()

        let panel = panel ?? makePanel()
        self.panel = panel
        moveToCursor(panel)
        presentWithoutActivating(panel)
        startKeyMonitor()
    }

    /// Shows the picker without making this app active.
    ///
    /// The window is a `.nonactivatingPanel`, so `orderFrontRegardless` puts it
    /// on screen and `makeKey` gives it keyboard focus while the app the user
    /// came from stays frontmost. That app therefore keeps the cursor in the
    /// field it had focused, and the synthetic ⌘V goes back to it when the
    /// panel closes. Calling `NSApp.activate` here would break exactly that.
    private func presentWithoutActivating(_ panel: ClipPickerPanel) {
        if activationPolicy?.activatesAppOnShow == true {
            NSApp.activate(ignoringOtherApps: true)
        }
        panel.orderFrontRegardless()
        panel.makeKey()
    }

    /// Opens the panel at the pointer, the way Windows' Win+V does.
    private func moveToCursor(_ panel: ClipPickerPanel) {
        let cursor = NSEvent.mouseLocation
        let screen = NSScreen.screens.first { $0.frame.contains(cursor) }
            ?? NSScreen.main
        guard let visibleFrame = screen?.visibleFrame else { return }

        panel.setFrameOrigin(
            PanelPlacement.origin(
                cursor: cursor,
                panelSize: panel.frame.size,
                visibleFrame: visibleFrame
            )
        )
    }

    func hide() {
        stopKeyMonitor()
        hidePreview()
        guard let panel, panel.isVisible else { return }
        panel.orderOut(nil)
        // Clicking away has already moved focus to the app the user chose, so
        // only hand focus back when this app still holds it. Re-activating the
        // target otherwise is what makes web-view apps reset their cursor to
        // the default input when the picker closes.
        if activationPolicy?.restoresTargetOnHide == true,
           NSApp.isActive,
           let previousApplication {
            NSApp.yieldActivation(to: previousApplication)
            previousApplication.activate()
        }
        previousApplication = nil
        activationPolicy = nil
    }

    // MARK: - Image preview

    /// Shows the image beside the picker in a panel that never takes key focus.
    ///
    /// The preview is sized to half the image's native pixel dimensions. On a
    /// Retina 2x screenshot that lands near its logical size — sharp, never
    /// upscaled, so small clippings don't pixelate. A screen-relative cap keeps
    /// very large captures from overflowing, and a small floor keeps tiny clips
    /// visible.
    private func showPreview(_ data: Data) {
        guard let image = NSImage(data: data), let panel else { return }

        let screen = panel.screen ?? NSScreen.main
        let visible = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)

        // NSImage.size is in points; use the bitmap's true pixel dimensions so
        // the sizing reflects the actual resolution the user captured.
        let nativeSize = Self.pixelSize(of: image) ?? image.size
        let aspect = nativeSize.width > 0 ? nativeSize.width / max(nativeSize.height, 1) : 1

        var width = nativeSize.width / 2
        var height = nativeSize.height / 2

        // Cap large captures at 90% of the screen, preserving aspect ratio.
        let maxWidth = visible.width * 0.9
        let maxHeight = visible.height * 0.9
        if width > maxWidth || height > maxHeight {
            let scale = min(maxWidth / width, maxHeight / height)
            width *= scale
            height *= scale
        }

        // Floor so a very small clip is still readable.
        let minWidth: CGFloat = 160
        if width < minWidth {
            width = minWidth
            height = width / aspect
        }

        let preview = previewPanel ?? makePreviewPanel()
        previewPanel = preview
        preview.setContentSize(NSSize(width: width, height: height))
        preview.contentView = NSHostingView(rootView: ImagePreviewContent(image: image))

        // Place to the right of the picker if it fits, otherwise to the left.
        let pickerFrame = panel.frame
        let gap: CGFloat = 12
        var originX = pickerFrame.maxX + gap
        if originX + width > visible.maxX {
            originX = pickerFrame.minX - gap - width
        }
        originX = max(visible.minX, min(originX, visible.maxX - width))
        let originY = min(max(visible.minY, pickerFrame.midY - height / 2), visible.maxY - height)

        preview.setFrameOrigin(NSPoint(x: originX, y: originY))
        preview.orderFront(nil)
    }

    private func hidePreview() {
        previewPanel?.orderOut(nil)
    }

    /// The image's true bitmap dimensions in pixels, or nil if it has no bitmap
    /// representation. NSImage.size reports points, which for a Retina capture
    /// is half the pixels — using that would cap the preview too aggressively.
    private static func pixelSize(of image: NSImage) -> NSSize? {
        var maxWidth = 0
        var maxHeight = 0
        for rep in image.representations {
            maxWidth = max(maxWidth, rep.pixelsWide)
            maxHeight = max(maxHeight, rep.pixelsHigh)
        }
        guard maxWidth > 0, maxHeight > 0 else { return nil }
        return NSSize(width: maxWidth, height: maxHeight)
    }

    private func makePreviewPanel() -> ImagePreviewPanel {
        let preview = ImagePreviewPanel(
            contentRect: NSRect(x: 0, y: 0, width: 400, height: 300),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        preview.level = .floating
        preview.hidesOnDeactivate = false
        preview.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        preview.isOpaque = false
        preview.backgroundColor = .clear
        preview.hasShadow = true
        preview.isMovableByWindowBackground = true
        return preview
    }

    private func makePanel() -> ClipPickerPanel {
        let panel = ClipPickerPanel(
            contentRect: NSRect(origin: .zero, size: ClipPickerView.panelSize),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.isMovableByWindowBackground = true
        panel.level = .floating
        panel.hidesOnDeactivate = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.delegate = self
        // The rounded corners come from the SwiftUI content, so the window
        // itself must not paint a square background behind them.
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        let hostingView = NSHostingView(
            rootView: ClipPickerView(viewModel: viewModel, promptViewModel: promptViewModel)
        )
        // Without this the hosting view propagates its intrinsic height to the
        // window, so the panel shrink-wraps to however many clips happen to be
        // in the list instead of keeping a fixed size.
        hostingView.sizingOptions = []
        panel.contentView = hostingView
        panel.setContentSize(ClipPickerView.panelSize)
        return panel
    }

    /// Intercepts key events before the search field sees them, so navigation
    /// keys keep working while the user is typing a query.
    private func startKeyMonitor() {
        guard keyMonitor == nil else { return }
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) {
            [weak self] event in
            guard let self, self.isVisible else { return event }
            guard let command = PickerCommand.from(
                keyCode: event.keyCode,
                modifiers: event.modifierFlags,
                focus: PickerFocus.effective(
                    stored: self.viewModel.focus,
                    textInputActive: self.panel?.firstResponder is NSTextView
                )
            ) else { return event }
            self.viewModel.handle(command)
            return nil
        }
    }

    private func stopKeyMonitor() {
        guard let keyMonitor else { return }
        NSEvent.removeMonitor(keyMonitor)
        self.keyMonitor = nil
    }

    // MARK: - NSWindowDelegate

    func windowDidResignKey(_ notification: Notification) {
        // Clicking the preview panel (a non-activating panel in the same app)
        // makes the picker resign key. That must not dismiss everything, so if
        // the pointer is over the preview, keep the picker up and re-key it.
        if let preview = previewPanel, preview.isVisible,
           preview.frame.contains(NSEvent.mouseLocation) {
            panel?.makeKey()
            return
        }
        hide()
    }
}
