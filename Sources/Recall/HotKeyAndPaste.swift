import AppKit
import ApplicationServices
import Carbon
import Foundation

final class GlobalHotKey {
    private var hotKeyRef: EventHotKeyRef?
    private var eventHandlerRef: EventHandlerRef?
    private let onTrigger: () -> Void

    init(keyCode: UInt32 = UInt32(kVK_ANSI_V), modifiers: UInt32 = UInt32(optionKey), onTrigger: @escaping () -> Void) {
        self.onTrigger = onTrigger
        register(keyCode: keyCode, modifiers: modifiers)
    }

    deinit {
        if let hotKeyRef { UnregisterEventHotKey(hotKeyRef) }
        if let eventHandlerRef { RemoveEventHandler(eventHandlerRef) }
    }

    private func register(keyCode: UInt32, modifiers: UInt32) {
        var eventSpec = EventTypeSpec(
            eventClass: OSType(kEventClassKeyboard),
            eventKind: UInt32(kEventHotKeyPressed)
        )

        let selfPtr = Unmanaged.passUnretained(self).toOpaque()
        let status = InstallEventHandler(
            GetApplicationEventTarget(),
            { _, event, userData -> OSStatus in
                guard let userData, let event else { return noErr }
                var hotKeyID = EventHotKeyID()
                let err = GetEventParameter(
                    event,
                    EventParamName(kEventParamDirectObject),
                    EventParamType(typeEventHotKeyID),
                    nil,
                    MemoryLayout<EventHotKeyID>.size,
                    nil,
                    &hotKeyID
                )
                guard err == noErr, hotKeyID.signature == OSType(0x52434C4C), hotKeyID.id == 1 else {
                    return noErr
                }
                let instance = Unmanaged<GlobalHotKey>.fromOpaque(userData).takeUnretainedValue()
                DispatchQueue.main.async {
                    instance.onTrigger()
                }
                return noErr
            },
            1,
            &eventSpec,
            selfPtr,
            &eventHandlerRef
        )

        guard status == noErr else { return }

        let hotKeyID = EventHotKeyID(signature: OSType(0x52434C4C), id: 1) // 'RCLL'
        let regStatus = RegisterEventHotKey(keyCode, modifiers, hotKeyID, GetApplicationEventTarget(), 0, &hotKeyRef)
        if regStatus != noErr {
            NSLog("Recall: Failed to register Option+V hotkey (OSStatus %d)", regStatus)
        }
    }
}

enum PasteEngine {
    static var hasAccessibilityPermission: Bool {
        AXIsProcessTrusted()
    }

    static func requestAccessibilityPermission() {
        let options: NSDictionary = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true]
        AXIsProcessTrustedWithOptions(options)
    }

    static func copyAndPaste(
        item: ClipItem,
        targetApp: NSRunningApplication?,
        store: ClipStore,
        monitor: ClipboardMonitor,
        hidePanel: () -> Void
    ) {
        let pb = NSPasteboard.general

        switch item.kind {
        case .image:
            guard let path = item.imagePath,
                  let data = try? Data(contentsOf: URL(fileURLWithPath: path)) else {
                hidePanel()
                return
            }
            pb.clearContents()
            pb.setData(data, forType: .png)
            if let img = NSImage(data: data), let tiff = img.tiffRepresentation {
                pb.setData(tiff, forType: .tiff)
            }
        default:
            let text = item.textContent ?? ""
            pb.clearContents()
            pb.setString(text, forType: .string)
        }

        monitor.suppressNextWrite()
        store.touch(id: item.id)
        hidePanel()

        if let targetApp, targetApp.processIdentifier != ProcessInfo.processInfo.processIdentifier {
            NSApp.yieldActivation(to: targetApp)
            targetApp.activate(options: [])
        }

        guard hasAccessibilityPermission else { return }

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.065) {
            synthesizeCommandV()
        }
    }

    private static func synthesizeCommandV() {
        // Use .privateState so physically held modifiers (e.g. Cmd from Cmd+1 or Shift) cannot corrupt Cmd+V
        let source = CGEventSource(stateID: .privateState)
        let keyV = CGKeyCode(kVK_ANSI_V)
        guard let keyDown = CGEvent(keyboardEventSource: source, virtualKey: keyV, keyDown: true),
              let keyUp = CGEvent(keyboardEventSource: source, virtualKey: keyV, keyDown: false) else {
            return
        }
        keyDown.flags = .maskCommand
        keyUp.flags = .maskCommand
        keyDown.post(tap: .cghidEventTap)
        keyUp.post(tap: .cghidEventTap)
    }
}

enum PopupPositioner {
    static func origin(for panelSize: NSSize) -> NSPoint {
        let anchor = focusedCaretAnchor() ?? NSEvent.mouseLocation
        let screen = NSScreen.screens.first(where: { NSMouseInRect(anchor, $0.frame, false) }) ?? NSScreen.main
        let visible = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)

        let margin: CGFloat = 12
        var x = anchor.x - 24
        var y = anchor.y - panelSize.height - 10

        if y < visible.minY + margin {
            y = anchor.y + 18
        }

        x = min(max(x, visible.minX + margin), visible.maxX - panelSize.width - margin)
        y = min(max(y, visible.minY + margin), visible.maxY - panelSize.height - margin)

        return NSPoint(x: round(x), y: round(y))
    }

    private static func focusedCaretAnchor() -> NSPoint? {
        guard AXIsProcessTrusted() else { return nil }
        let systemWide = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(systemWide, 0.12)

        var focusedObj: CFTypeRef?
        guard AXUIElementCopyAttributeValue(systemWide, kAXFocusedUIElementAttribute as CFString, &focusedObj) == .success,
              let focused = focusedObj,
              CFGetTypeID(focused) == AXUIElementGetTypeID() else {
            return nil
        }
        let element = unsafeBitCast(focused, to: AXUIElement.self)
        AXUIElementSetMessagingTimeout(element, 0.12)

        var rangeObj: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXSelectedTextRangeAttribute as CFString, &rangeObj) == .success,
              let rangeVal = rangeObj else {
            return nil
        }

        var boundsObj: CFTypeRef?
        guard AXUIElementCopyParameterizedAttributeValue(
            element,
            kAXBoundsForRangeParameterizedAttribute as CFString,
            rangeVal,
            &boundsObj
        ) == .success,
              let boundsVal = boundsObj,
              CFGetTypeID(boundsVal) == AXValueGetTypeID() else {
            return nil
        }

        var rect = CGRect.zero
        let axVal = unsafeBitCast(boundsVal, to: AXValue.self)
        guard AXValueGetValue(axVal, .cgRect, &rect),
              rect.width >= 0, rect.height > 0,
              rect.origin.x != 0 || rect.origin.y != 0 else {
            return nil
        }

        let primaryHeight = NSScreen.screens.first?.frame.height ?? 900
        let point = NSPoint(x: rect.minX, y: primaryHeight - rect.maxY)

        // Ensure caret point actually lies on a connected screen; otherwise fall back to mouse cursor
        guard NSScreen.screens.contains(where: { NSMouseInRect(point, $0.frame, false) }) else {
            return nil
        }
        return point
    }
}
