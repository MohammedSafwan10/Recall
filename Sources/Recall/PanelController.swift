import AppKit
import Carbon
import SwiftUI

final class RecallPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

@MainActor
final class PanelController {
    private let panel: RecallPanel
    private let viewModel: RecallViewModel
    private let store: ClipStore
    private let monitor: ClipboardMonitor
    private var previousApp: NSRunningApplication?
    private var localKeyMonitor: Any?
    private var globalClickMonitor: Any?
    private var resignObserver: NSObjectProtocol?
    private var activeOCRToken: UUID?

    var isVisible: Bool { panel.isVisible }

    init(store: ClipStore, monitor: ClipboardMonitor) {
        self.store = store
        self.monitor = monitor
        self.viewModel = RecallViewModel(store: store)

        let size = NSSize(width: 356, height: 430)
        let panel = RecallPanel(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.nonactivatingPanel, .borderless, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        panel.level = .floating
        panel.isFloatingPanel = true
        panel.hidesOnDeactivate = false
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = true
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
        panel.animationBehavior = .utilityWindow

        let hostingView = NSHostingView(rootView: RecallView(model: viewModel))
        hostingView.frame = NSRect(origin: .zero, size: size)
        panel.contentView = hostingView

        self.panel = panel

        viewModel.onPaste = { [weak self] item in
            guard let self else { return }
            let target = self.previousApp
            PasteEngine.copyAndPaste(
                item: item,
                targetApp: target,
                store: self.store,
                monitor: self.monitor,
                hidePanel: { [weak self] in self?.hide() }
            )
        }
        viewModel.onDismiss = { [weak self] in
            self?.hide()
        }
        viewModel.onExtractText = { [weak self] item in
            self?.extractText(from: item)
        }

        resignObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.didResignKeyNotification,
            object: panel,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.hide()
            }
        }
    }

    deinit {
        if let resignObserver {
            NotificationCenter.default.removeObserver(resignObserver)
        }
    }

    func toggle() {
        if panel.isVisible {
            hide()
        } else {
            show()
        }
    }

    func show() {
        let front = NSWorkspace.shared.frontmostApplication
        if front?.processIdentifier != ProcessInfo.processInfo.processIdentifier {
            previousApp = front
        }
        viewModel.prepareForOpen()
        let origin = PopupPositioner.origin(for: panel.frame.size)
        panel.setFrameOrigin(origin)
        panel.orderFrontRegardless()
        panel.makeKey()
        installMonitors()
    }

    func hide() {
        removeMonitors()
        activeOCRToken = nil
        viewModel.isExtractingText = false
        viewModel.prepareForHide()
        panel.orderOut(nil)
    }

    func reloadIfVisible() {
        if panel.isVisible {
            viewModel.reload()
        }
    }

    func clearUnpinned(kind: ClipKind? = nil) {
        viewModel.clearUnpinned(kind: kind)
    }

    private func extractText(from item: ClipItem) {
        guard !viewModel.isExtractingText,
              item.kind == .image,
              let path = item.imagePath else { return }

        let token = UUID()
        activeOCRToken = token
        viewModel.isExtractingText = true
        viewModel.showToast("Scanning text…", autoDismiss: false)

        TextRecognizer.recognizeText(at: path) { [weak self] result in
            guard let self, self.activeOCRToken == token else { return }
            self.activeOCRToken = nil
            self.viewModel.isExtractingText = false

            switch result {
            case .success(let text):
                guard !text.isEmpty else {
                    self.viewModel.showToast("No text found")
                    return
                }
                let pb = NSPasteboard.general
                pb.clearContents()
                pb.setString(text, forType: .string)
                self.monitor.suppressNextWrite()

                let lineCount = text.components(separatedBy: .newlines).filter { !$0.isEmpty }.count
                let summary = lineCount == 1 ? "Copied 1 line" : "Copied \(lineCount) lines"
                self.viewModel.showToast(summary)

                self.store.saveTextAsync(text, sourceApp: "OCR") { [weak self] in
                    DispatchQueue.main.async {
                        self?.reloadIfVisible()
                    }
                }
            case .failure(let error):
                NSLog("Recall: OCR failed: %@", error.localizedDescription)
                self.viewModel.showToast("Could not read text")
            }
        }
    }

    private func installMonitors() {
        removeMonitors()

        localKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, self.panel.isVisible else { return event }
            return self.handleKeyDown(event) ? nil : event
        }

        globalClickMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            guard let self, self.panel.isVisible else { return }
            self.hide()
        }
    }

    private func removeMonitors() {
        if let localKeyMonitor {
            NSEvent.removeMonitor(localKeyMonitor)
            self.localKeyMonitor = nil
        }
        if let globalClickMonitor {
            NSEvent.removeMonitor(globalClickMonitor)
            self.globalClickMonitor = nil
        }
    }

    private func handleKeyDown(_ event: NSEvent) -> Bool {
        // Respect active IME composition (CJK/dead keys)
        if let textView = panel.firstResponder as? NSTextView, textView.hasMarkedText() {
            return false
        }

        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)

        switch Int(event.keyCode) {
        case kVK_Escape:
            if viewModel.previewItem != nil {
                viewModel.previewItem = nil
            } else {
                hide()
            }
            return true
        case kVK_Space where (flags == .option) || (flags.isEmpty && (viewModel.query.isEmpty || viewModel.previewItem != nil)):
            viewModel.togglePreviewSelected()
            return true
        case kVK_DownArrow:
            if viewModel.previewItem == nil {
                viewModel.moveSelection(delta: 1)
                return true
            }
            return false
        case kVK_UpArrow:
            if viewModel.previewItem == nil {
                viewModel.moveSelection(delta: -1)
                return true
            }
            return false
        case kVK_Return, kVK_ANSI_KeypadEnter:
            if let item = viewModel.previewItem {
                viewModel.onPaste?(item)
            } else {
                viewModel.pasteSelected()
            }
            return true
        case kVK_Tab:
            viewModel.cycleFilter(forward: !flags.contains(.shift))
            return true
        case kVK_ANSI_P where flags == .command:
            viewModel.togglePinSelected()
            return true
        case kVK_ANSI_T where flags == .command:
            viewModel.extractTextSelected()
            return true
        case kVK_ANSI_T where flags.isEmpty && viewModel.previewItem?.kind == .image:
            return viewModel.extractTextSelected()
        case kVK_Delete where flags == .command:
            // Only delete a clip when not actively clearing text in the search field
            if viewModel.query.isEmpty {
                viewModel.deleteSelected()
                return true
            }
            return false
        default:
            break
        }

        // Cmd+1 ... Cmd+9 quick paste by hardware keyCode (works on AZERTY/international layouts)
        if flags == .command, let quickIndex = Self.quickDigitIndex(for: Int(event.keyCode)) {
            viewModel.pasteAt(quickIndex)
            return true
        }

        return false
    }

    private static func quickDigitIndex(for keyCode: Int) -> Int? {
        switch keyCode {
        case kVK_ANSI_1: return 0
        case kVK_ANSI_2: return 1
        case kVK_ANSI_3: return 2
        case kVK_ANSI_4: return 3
        case kVK_ANSI_5: return 4
        case kVK_ANSI_6: return 5
        case kVK_ANSI_7: return 6
        case kVK_ANSI_8: return 7
        case kVK_ANSI_9: return 8
        default: return nil
        }
    }
}
