import AppKit
import Foundation
import ServiceManagement
import Sparkle

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, SPUStandardUserDriverDelegate {
    private var statusItem: NSStatusItem!
    private var store: ClipStore!
    private var monitor: ClipboardMonitor!
    private var screenshotWatcher: ScreenshotWatcher!
    private var panelController: PanelController!
    private var hotKey: GlobalHotKey!
    private var updaterController: SPUStandardUpdaterController!
    private var pendingUpdateVersion: String?

    nonisolated var supportsGentleScheduledUpdateReminders: Bool { true }

    nonisolated func standardUserDriverShouldHandleShowingScheduledUpdate(
        _ update: SUAppcastItem,
        andInImmediateFocus immediateFocus: Bool
    ) -> Bool {
        false
    }

    nonisolated func standardUserDriverWillHandleShowingUpdate(
        _ handleShowingUpdate: Bool,
        forUpdate update: SUAppcastItem,
        state: SPUUserUpdateState
    ) {
        let ver = update.displayVersionString
        DispatchQueue.main.async { [weak self] in
            self?.pendingUpdateVersion = ver
        }
    }

    nonisolated func standardUserDriverDidReceiveUserAttention(forUpdate update: SUAppcastItem) {
        DispatchQueue.main.async { [weak self] in
            self?.pendingUpdateVersion = nil
        }
    }

    nonisolated func standardUserDriverWillFinishUpdateSession() {
        DispatchQueue.main.async { [weak self] in
            self?.pendingUpdateVersion = nil
        }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        if let bundleID = Bundle.main.bundleIdentifier {
            let others = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
                .filter { $0.processIdentifier != ProcessInfo.processInfo.processIdentifier && !$0.isTerminated }
            if !others.isEmpty {
                NSApp.terminate(nil)
                return
            }
        }
        NSApp.setActivationPolicy(.accessory)

        store = ClipStore()
        monitor = ClipboardMonitor(store: store)
        screenshotWatcher = ScreenshotWatcher(store: store, monitor: monitor)
        panelController = PanelController(store: store, monitor: monitor)

        monitor.onChange = { [weak self] in
            DispatchQueue.main.async {
                self?.panelController.reloadIfVisible()
            }
        }
        monitor.start()

        screenshotWatcher.onCapture = { [weak self] in
            DispatchQueue.main.async {
                self?.panelController.reloadIfVisible()
            }
        }
        screenshotWatcher.start()

        hotKey = GlobalHotKey { [weak self] in
            self?.panelController.toggle()
        }

        updaterController = SPUStandardUpdaterController(
            startingUpdater: true,
            updaterDelegate: nil,
            userDriverDelegate: self
        )

        setupMenuBar()
    }

    func applicationWillTerminate(_ notification: Notification) {
        screenshotWatcher?.stop()
        monitor?.stop()
    }

    private func setupMenuBar() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        if let button = statusItem.button {
            button.image = NSImage(systemSymbolName: "doc.on.clipboard", accessibilityDescription: "Recall")
            button.image?.isTemplate = true
        }

        let menu = NSMenu()
        menu.delegate = self
        statusItem.menu = menu
    }

    @objc private func openRecall() {
        panelController.show()
    }

    @objc private func requestAutoPaste() {
        PasteEngine.requestAccessibilityPermission()
    }

    @objc private func openFilesAndFoldersSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_FilesAndFolders") {
            NSWorkspace.shared.open(url)
        }
    }

    @objc private func toggleAutoCopyScreenshots() {
        let next = !ScreenshotWatcher.isEnabled
        ScreenshotWatcher.isEnabled = next
        if next {
            screenshotWatcher.start()
        } else {
            screenshotWatcher.stop()
        }
    }

    @objc private func toggleInstantScreenshots() {
        let next = !ScreenshotWatcher.isInstantScreenshotsEnabled
        ScreenshotWatcher.setInstantScreenshotsEnabled(next)
    }

    @objc private func toggleLaunchAtLogin() {
        if SMAppService.mainApp.status == .requiresApproval {
            SMAppService.openSystemSettingsLoginItems()
            return
        }
        do {
            if SMAppService.mainApp.status == .enabled {
                try SMAppService.mainApp.unregister()
            } else {
                try SMAppService.mainApp.register()
            }
        } catch {
            NSLog("Recall: Launch at Login toggle failed: %@", error.localizedDescription)
        }
    }

    @objc private func clearUnpinnedAll() {
        panelController.clearUnpinned(kind: nil)
    }

    @objc private func clearUnpinnedImages() {
        panelController.clearUnpinned(kind: .image)
    }

    @objc private func clearUnpinnedLinks() {
        panelController.clearUnpinned(kind: .link)
    }

    @objc private func clearUnpinnedCode() {
        panelController.clearUnpinned(kind: .code)
    }

    @objc private func setTextLimit(_ sender: NSMenuItem) {
        store.maxUnpinnedText = sender.tag
    }

    @objc private func setImageLimit(_ sender: NSMenuItem) {
        store.maxUnpinnedImages = sender.tag
    }

    @objc private func checkForUpdates() {
        NSApp.activate(ignoringOtherApps: true)
        updaterController.checkForUpdates(nil)
    }

    @objc private func quitApp() {
        NSApp.terminate(nil)
    }
}

extension AppDelegate: NSMenuDelegate {
    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()

        let openItem = NSMenuItem(title: "Open Recall (⌥V)", action: #selector(openRecall), keyEquivalent: "")
        openItem.target = self
        menu.addItem(openItem)

        if !PasteEngine.hasAccessibilityPermission {
            let permItem = NSMenuItem(title: "Allow Auto-Paste (Accessibility)…", action: #selector(requestAutoPaste), keyEquivalent: "")
            permItem.target = self
            menu.addItem(permItem)
        }

        menu.addItem(.separator())

        screenshotWatcher.refreshIfNeeded()

        let screenshotItem = NSMenuItem(title: "Auto-Copy Screenshots", action: #selector(toggleAutoCopyScreenshots), keyEquivalent: "")
        screenshotItem.target = self
        screenshotItem.state = ScreenshotWatcher.isEnabled ? .on : .off
        menu.addItem(screenshotItem)

        let instantItem = NSMenuItem(title: "Instant Screenshots (Skip 5s Preview)", action: #selector(toggleInstantScreenshots), keyEquivalent: "")
        instantItem.target = self
        instantItem.state = ScreenshotWatcher.isInstantScreenshotsEnabled ? .on : .off
        menu.addItem(instantItem)

        if ScreenshotWatcher.isEnabled && screenshotWatcher.needsFolderPermission {
            let folderPerm = NSMenuItem(title: "Grant Folder Access for Screenshots…", action: #selector(openFilesAndFoldersSettings), keyEquivalent: "")
            folderPerm.target = self
            menu.addItem(folderPerm)
        }

        let loginStatus = SMAppService.mainApp.status
        let loginTitle = loginStatus == .requiresApproval ? "Launch at Login (Approve in Settings…)" : "Launch at Login"
        let loginItem = NSMenuItem(title: loginTitle, action: #selector(toggleLaunchAtLogin), keyEquivalent: "")
        loginItem.target = self
        loginItem.state = loginStatus == .enabled ? .on : .off
        menu.addItem(loginItem)

        // History Limits submenu
        let limitsItem = NSMenuItem(title: "History Limits", action: nil, keyEquivalent: "")
        let limitsMenu = NSMenu()

        let textHeader = NSMenuItem(title: "Text Items (Unpinned)", action: nil, keyEquivalent: "")
        textHeader.isEnabled = false
        limitsMenu.addItem(textHeader)
        for cap in [500, 2000, 5000, 10000] {
            let item = NSMenuItem(title: "\(cap)", action: #selector(setTextLimit(_:)), keyEquivalent: "")
            item.target = self
            item.tag = cap
            item.state = store.maxUnpinnedText == cap ? .on : .off
            limitsMenu.addItem(item)
        }

        limitsMenu.addItem(.separator())

        let imgHeader = NSMenuItem(title: "Images (Unpinned)", action: nil, keyEquivalent: "")
        imgHeader.isEnabled = false
        limitsMenu.addItem(imgHeader)
        for cap in [25, 50, 100, 250] {
            let item = NSMenuItem(title: "\(cap)", action: #selector(setImageLimit(_:)), keyEquivalent: "")
            item.target = self
            item.tag = cap
            item.state = store.maxUnpinnedImages == cap ? .on : .off
            limitsMenu.addItem(item)
        }

        limitsItem.submenu = limitsMenu
        menu.addItem(limitsItem)

        // Clear History submenu (always preserves pinned items)
        let clearItem = NSMenuItem(title: "Clear History", action: nil, keyEquivalent: "")
        let clearMenu = NSMenu()

        let clearAll = NSMenuItem(title: "All Unpinned", action: #selector(clearUnpinnedAll), keyEquivalent: "")
        clearAll.target = self
        clearMenu.addItem(clearAll)

        let clearImgs = NSMenuItem(title: "Unpinned Images", action: #selector(clearUnpinnedImages), keyEquivalent: "")
        clearImgs.target = self
        clearMenu.addItem(clearImgs)

        let clearLinks = NSMenuItem(title: "Unpinned Links", action: #selector(clearUnpinnedLinks), keyEquivalent: "")
        clearLinks.target = self
        clearMenu.addItem(clearLinks)

        let clearCode = NSMenuItem(title: "Unpinned Code", action: #selector(clearUnpinnedCode), keyEquivalent: "")
        clearCode.target = self
        clearMenu.addItem(clearCode)

        clearItem.submenu = clearMenu
        menu.addItem(clearItem)

        menu.addItem(.separator())

        let updateTitle = pendingUpdateVersion.map { "Update Available (v\($0))…" } ?? "Check for Updates…"
        let updateItem = NSMenuItem(title: updateTitle, action: #selector(checkForUpdates), keyEquivalent: "")
        updateItem.target = self
        updateItem.isEnabled = updaterController.updater.canCheckForUpdates || pendingUpdateVersion != nil
        menu.addItem(updateItem)

        let quitItem = NSMenuItem(title: "Quit Recall", action: #selector(quitApp), keyEquivalent: "q")
        quitItem.target = self
        menu.addItem(quitItem)
    }
}

MainActor.assumeIsolated {
    let app = NSApplication.shared
    let delegate = AppDelegate()
    app.delegate = delegate
    withExtendedLifetime(delegate) {
        app.run()
    }
}
