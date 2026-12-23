import AppKit
import Darwin
import Foundation
import ImageIO
import UniformTypeIdentifiers

final class ScreenshotWatcher {
    static let enabledKey = "recall.autoCopyScreenshots"

    private let store: ClipStore
    private let monitor: ClipboardMonitor
    private let queue = DispatchQueue(label: "com.recall.screenshots", qos: .utility)

    // Strictly accessed on `queue`
    private var source: DispatchSourceFileSystemObject?
    private var watchURL: URL?
    private var hasSeeded = false
    private var seenNames: Set<String> = []
    private var pendingRetries: [String: (attempts: Int, lastSize: Int64)] = [:]
    private var pendingScan: DispatchWorkItem?
    private var generation: UInt64 = 0

    // Accessed on main thread
    private(set) var needsFolderPermission = false
    var onCapture: (() -> Void)?

    static var isEnabled: Bool {
        get {
            if UserDefaults.standard.object(forKey: enabledKey) == nil {
                return true
            }
            return UserDefaults.standard.bool(forKey: enabledKey)
        }
        set {
            UserDefaults.standard.set(newValue, forKey: enabledKey)
        }
    }

    static var isInstantScreenshotsEnabled: Bool {
        let domain = "com.apple.screencapture" as CFString
        CFPreferencesAppSynchronize(domain)
        guard let showThumbnail = CFPreferencesCopyAppValue("show-thumbnail" as CFString, domain) as? Bool else {
            return false
        }
        return !showThumbnail
    }

    static func setInstantScreenshotsEnabled(_ enabled: Bool) {
        let domain = "com.apple.screencapture" as CFString
        let showThumbnail: CFBoolean = enabled ? kCFBooleanFalse : kCFBooleanTrue
        CFPreferencesSetAppValue("show-thumbnail" as CFString, showThumbnail, domain)
        CFPreferencesAppSynchronize(domain)

        DispatchQueue.global(qos: .userInitiated).async {
            let task = Process()
            task.executableURL = URL(fileURLWithPath: "/usr/bin/killall")
            task.arguments = ["SystemUIServer"]
            task.standardOutput = FileHandle.nullDevice
            task.standardError = FileHandle.nullDevice
            do {
                try task.run()
                task.waitUntilExit()
            } catch {
                NSLog("Recall: Failed to restart SystemUIServer: %@", error.localizedDescription)
            }
        }
    }

    init(store: ClipStore, monitor: ClipboardMonitor) {
        self.store = store
        self.monitor = monitor
    }

    deinit {
        pendingScan?.cancel()
        source?.cancel()
    }

    func start() {
        guard Self.isEnabled else { return }
        let folder = Self.screenshotDirectory()
        queue.async { [weak self] in
            self?.startUnlocked(folder: folder)
        }
    }

    func stop() {
        queue.async { [weak self] in
            self?.stopUnlocked()
        }
    }

    func refreshIfNeeded() {
        guard Self.isEnabled else { return }
        let folder = Self.screenshotDirectory()
        queue.async { [weak self] in
            guard let self else { return }
            if self.source == nil || self.watchURL?.path != folder.path {
                self.startUnlocked(folder: folder)
            }
        }
    }

    private func stopUnlocked() {
        generation &+= 1
        pendingScan?.cancel()
        pendingScan = nil
        pendingRetries.removeAll()
        source?.cancel()
        source = nil
        watchURL = nil
        hasSeeded = false
    }

    private func startUnlocked(folder: URL) {
        stopUnlocked()
        watchURL = folder
        seedExistingUnlocked(in: folder)

        let fd = open(folder.path, O_EVTONLY)
        guard fd >= 0 else {
            DispatchQueue.main.async { [weak self] in
                self?.needsFolderPermission = true
            }
            NSLog("Recall: Could not watch screenshot folder %@", folder.path)
            return
        }

        let src = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: fd,
            eventMask: [.write, .rename, .delete, .revoke],
            queue: queue
        )
        let myGen = generation
        src.setEventHandler { [weak self] in
            guard let self, self.generation == myGen else { return }
            let flags = src.data
            if !flags.intersection([.rename, .delete, .revoke]).isEmpty {
                let refreshed = Self.screenshotDirectory()
                self.queue.asyncAfter(deadline: .now() + 0.4) { [weak self] in
                    guard let self, self.generation == myGen else { return }
                    self.startUnlocked(folder: refreshed)
                }
                return
            }
            self.scheduleScanUnlocked()
        }
        src.setCancelHandler {
            close(fd)
        }
        source = src
        src.resume()
    }

    private static func screenshotDirectory() -> URL {
        CFPreferencesAppSynchronize("com.apple.screencapture" as CFString)
        if let custom = UserDefaults(suiteName: "com.apple.screencapture")?.string(forKey: "location"),
           !custom.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let expanded = (custom as NSString).expandingTildeInPath
            var isDir: ObjCBool = false
            if FileManager.default.fileExists(atPath: expanded, isDirectory: &isDir), isDir.boolValue {
                return URL(fileURLWithPath: expanded, isDirectory: true)
            }
        }
        return FileManager.default.urls(for: .desktopDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Desktop", isDirectory: true)
    }

    private func seedExistingUnlocked(in folder: URL) {
        do {
            let names = try FileManager.default.contentsOfDirectory(atPath: folder.path)
            seenNames = Set(names)
            hasSeeded = true
            DispatchQueue.main.async { [weak self] in
                self?.needsFolderPermission = false
            }
        } catch {
            seenNames = []
            hasSeeded = false
            DispatchQueue.main.async { [weak self] in
                self?.needsFolderPermission = true
            }
        }
    }

    private func scheduleScanUnlocked() {
        pendingScan?.cancel()
        let myGen = generation
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.generation == myGen else { return }
            self.scanForNewScreenshotsUnlocked(gen: myGen)
        }
        pendingScan = work
        queue.asyncAfter(deadline: .now() + 0.16, execute: work)
    }

    private func scanForNewScreenshotsUnlocked(gen: UInt64) {
        guard let folder = watchURL else { return }
        let names: [String]
        do {
            names = try FileManager.default.contentsOfDirectory(atPath: folder.path)
        } catch {
            DispatchQueue.main.async { [weak self] in
                self?.needsFolderPermission = true
            }
            return
        }

        DispatchQueue.main.async { [weak self] in
            self?.needsFolderPermission = false
        }

        // First successful read after permission grant: seed only, never flood old screenshots
        if !hasSeeded {
            seenNames = Set(names)
            hasSeeded = true
            return
        }

        let currentSet = Set(names)
        // Drop deleted files from seenNames & pendingRetries
        seenNames.formIntersection(currentSet)
        pendingRetries = pendingRetries.filter { currentSet.contains($0.key) }

        let imageExts: Set<String> = ["png", "jpg", "jpeg", "heic", "tiff", "tif", "webp"]
        let now = Date()
        var ready: [(name: String, url: URL, date: Date)] = []
        var needsRetry = false

        for name in names where !seenNames.contains(name) {
            if name.hasPrefix(".") { continue }
            let url = folder.appendingPathComponent(name)
            let ext = url.pathExtension.lowercased()
            guard imageExts.contains(ext) else {
                seenNames.insert(name)
                continue
            }

            let attrs = try? FileManager.default.attributesOfItem(atPath: url.path)
            let size = (attrs?[.size] as? Int64) ?? 0
            let modDate = (attrs?[.modificationDate] as? Date) ?? now

            // Ignore old screenshots copied/dragged into the folder
            if now.timeIntervalSince(modDate) > 60 {
                seenNames.insert(name)
                pendingRetries.removeValue(forKey: name)
                continue
            }

            let prev = pendingRetries[name]
            let attempts = (prev?.attempts ?? 0) + 1
            let isShot = isMacScreenshot(url: url)

            // Wait until file is non-empty, size stabilized (or complete image), and xattr is present
            let stable = size > 0 && (prev?.lastSize == size || isCompleteImage(url: url))
            if isShot && stable {
                seenNames.insert(name)
                pendingRetries.removeValue(forKey: name)
                ready.append((name, url, modDate))
            } else if attempts < 15 {
                pendingRetries[name] = (attempts: attempts, lastSize: size)
                needsRetry = true
            } else {
                // Hard cap reached (e.g. non-screenshot PNG or 0-byte file): stop retrying
                seenNames.insert(name)
                pendingRetries.removeValue(forKey: name)
            }
        }

        if needsRetry {
            scheduleScanUnlocked()
        }

        guard !ready.isEmpty else { return }
        let ordered = ready.sorted { $0.date < $1.date }
        for (idx, item) in ordered.enumerated() {
            let copyToClipboard = (idx == ordered.count - 1)
            handleScreenshotUnlocked(at: item.url, copyToClipboard: copyToClipboard, gen: gen)
        }
    }

    private func isMacScreenshot(url: URL) -> Bool {
        getxattr(url.path, "com.apple.metadata:kMDItemIsScreenCapture", nil, 0, 0, XATTR_NOFOLLOW) > 0
    }

    private func isCompleteImage(url: URL) -> Bool {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil) else { return false }
        return CGImageSourceGetStatus(src) == .statusComplete
    }

    private func handleScreenshotUnlocked(at url: URL, copyToClipboard: Bool, gen: UInt64) {
        guard let rawData = try? Data(contentsOf: url), !rawData.isEmpty else { return }

        let pngData: Data
        if url.pathExtension.lowercased() == "png" {
            pngData = rawData
        } else {
            guard let src = CGImageSourceCreateWithData(rawData as CFData, nil),
                  let cgImage = CGImageSourceCreateImageAtIndex(src, 0, nil),
                  let out = NSMutableData() as CFMutableData?,
                  let dest = CGImageDestinationCreateWithData(out, UTType.png.identifier as CFString, 1, nil) else {
                return
            }
            CGImageDestinationAddImage(dest, cgImage, nil)
            guard CGImageDestinationFinalize(dest) else { return }
            pngData = out as Data
        }

        DispatchQueue.main.async { [weak self] in
            guard let self, Self.isEnabled else { return }
            if copyToClipboard {
                let pb = NSPasteboard.general
                pb.clearContents()
                pb.setData(pngData, forType: .png)
                self.monitor.suppressNextWrite()
            }
            self.store.saveImageAsync(rawData: pngData, isTIFF: false, sourceApp: "Screenshot") { [weak self] in
                self?.onCapture?()
            }
        }
    }
}
