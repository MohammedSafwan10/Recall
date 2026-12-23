import AppKit
import SwiftUI

final class ImageThumbCache {
    static let shared = ImageThumbCache()
    private let cache = NSCache<NSString, NSImage>()

    init() {
        cache.countLimit = 120
    }

    func image(at path: String) -> NSImage? {
        let key = path as NSString
        if let cached = cache.object(forKey: key) {
            return cached
        }
        guard let img = NSImage(contentsOfFile: path) else { return nil }
        cache.setObject(img, forKey: key)
        return img
    }
}

@MainActor
final class RecallViewModel: ObservableObject {
    @Published var items: [ClipItem] = []
    @Published var query: String = "" {
        didSet { if !isPreparing { reload() } }
    }
    @Published var filter: ClipFilter = .all {
        didSet { if !isPreparing { reload() } }
    }
    @Published var selectedIndex: Int = 0
    @Published var keyboardScrollTrigger: Int = 0
    @Published var previewItem: ClipItem?
    @Published var hasAutoPaste: Bool = PasteEngine.hasAccessibilityPermission
    @Published var focusToken: UUID = UUID()
    @Published var isPanelOpen: Bool = false
    @Published var statusToast: String?
    @Published var isExtractingText: Bool = false

    private var isPreparing = false
    private var toastClearWorkItem: DispatchWorkItem?
    private let store: ClipStore
    var onPaste: ((ClipItem) -> Void)?
    var onDismiss: (() -> Void)?
    var onExtractText: ((ClipItem) -> Void)?

    init(store: ClipStore) {
        self.store = store
        reload()
    }

    func prepareForOpen() {
        isPreparing = true
        query = ""
        filter = .all
        previewItem = nil
        clearToast()
        isPreparing = false
        hasAutoPaste = PasteEngine.hasAccessibilityPermission
        reload()
        selectedIndex = 0
        isPanelOpen = true
        focusToken = UUID()
    }

    func prepareForHide() {
        previewItem = nil
        isPanelOpen = false
        clearToast()
    }

    func showToast(_ message: String, autoDismiss: Bool = true) {
        toastClearWorkItem?.cancel()
        toastClearWorkItem = nil
        statusToast = message
        guard autoDismiss else { return }
        let work = DispatchWorkItem { [weak self] in
            self?.statusToast = nil
            self?.toastClearWorkItem = nil
        }
        toastClearWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.2, execute: work)
    }

    func clearToast() {
        toastClearWorkItem?.cancel()
        toastClearWorkItem = nil
        statusToast = nil
    }

    @discardableResult
    func extractTextSelected() -> Bool {
        if let preview = previewItem {
            guard preview.kind == .image else { return false }
            onExtractText?(preview)
            return true
        }
        guard items.indices.contains(selectedIndex), items[selectedIndex].kind == .image else {
            return false
        }
        onExtractText?(items[selectedIndex])
        return true
    }

    func togglePreviewSelected() {
        if previewItem != nil {
            previewItem = nil
        } else if items.indices.contains(selectedIndex) {
            previewItem = items[selectedIndex]
        }
    }

    func reload() {
        items = store.fetch(filter: filter, query: query, limit: 200)
        if items.isEmpty {
            selectedIndex = 0
        } else if selectedIndex >= items.count {
            selectedIndex = max(0, items.count - 1)
        }
    }

    func moveSelection(delta: Int) {
        guard !items.isEmpty else { return }
        selectedIndex = (selectedIndex + delta + items.count) % items.count
        keyboardScrollTrigger += 1
    }

    func cycleFilter(forward: Bool = true) {
        let all = ClipFilter.allCases
        guard let idx = all.firstIndex(of: filter) else { return }
        let next = (idx + (forward ? 1 : -1) + all.count) % all.count
        filter = all[next]
        selectedIndex = 0
    }

    func pasteSelected() {
        guard items.indices.contains(selectedIndex) else { return }
        onPaste?(items[selectedIndex])
    }

    func pasteAt(_ index: Int) {
        guard items.indices.contains(index) else { return }
        onPaste?(items[index])
    }

    func togglePinSelected() {
        guard items.indices.contains(selectedIndex) else { return }
        togglePin(items[selectedIndex])
    }

    func togglePin(_ item: ClipItem) {
        store.togglePin(id: item.id)
        reload()
    }

    func deleteSelected() {
        guard items.indices.contains(selectedIndex) else { return }
        delete(items[selectedIndex])
    }

    func delete(_ item: ClipItem) {
        store.delete(item: item)
        reload()
    }

    func clearUnpinned(kind: ClipKind? = nil) {
        store.clearUnpinned(kind: kind)
        reload()
    }
}

struct VisualEffectBackground: NSViewRepresentable {
    var material: NSVisualEffectView.Material = .menu
    var blendingMode: NSVisualEffectView.BlendingMode = .behindWindow

    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = material
        view.blendingMode = blendingMode
        view.state = .active
        view.wantsLayer = true
        return view
    }

    func updateNSView(_ nsView: NSVisualEffectView, context: Context) {
        nsView.material = material
        nsView.blendingMode = blendingMode
    }
}

final class DragHandleNSView: NSView {
    override func mouseDown(with event: NSEvent) {
        window?.performDrag(with: event)
    }
}

struct WindowDragArea: NSViewRepresentable {
    func makeNSView(context: Context) -> DragHandleNSView {
        DragHandleNSView()
    }

    func updateNSView(_ nsView: DragHandleNSView, context: Context) {}
}

struct RecallView: View {
    @ObservedObject var model: RecallViewModel
    @FocusState private var searchFocused: Bool
    @State private var hoveredID: Int64?

    var body: some View {
        ZStack {
            VisualEffectBackground(material: .menu, blendingMode: .behindWindow)

            VStack(spacing: 0) {
                ZStack {
                    WindowDragArea()
                    Capsule()
                        .fill(Color.primary.opacity(0.18))
                        .frame(width: 34, height: 3.5)
                }
                .frame(height: 14)

                if let item = model.previewItem {
                    fullPreviewView(for: item)
                } else {
                    headerBar
                    filterBar
                    Divider().opacity(0.28)
                    contentList
                    if !model.hasAutoPaste {
                        Divider().opacity(0.28)
                        footerBar
                    }
                }
            }

            if let toast = model.statusToast {
                VStack {
                    Spacer()
                    Text(toast)
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(.primary)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .background(.regularMaterial, in: Capsule())
                        .overlay(
                            Capsule()
                                .strokeBorder(Color.primary.opacity(0.14), lineWidth: 0.75)
                        )
                        .shadow(color: .black.opacity(0.18), radius: 8, y: 2)
                        .padding(.bottom, model.hasAutoPaste ? 12 : 34)
                }
                .allowsHitTesting(false)
                .transition(.opacity)
            }
        }
        .animation(.easeOut(duration: 0.16), value: model.statusToast)
        .frame(width: 356, height: 430)
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.11), lineWidth: 0.75)
        )
        .onChange(of: model.isPanelOpen) { _, open in
            searchFocused = open
        }
        .onChange(of: model.focusToken) { _, _ in
            DispatchQueue.main.async {
                searchFocused = true
            }
        }
        .onAppear {
            DispatchQueue.main.async {
                searchFocused = true
            }
        }
    }

    private var headerBar: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 13, weight: .regular))
                .foregroundStyle(.tertiary)

            TextField("Search clipboard…", text: $model.query)
                .textFieldStyle(.plain)
                .font(.system(size: 13.5))
                .focused($searchFocused)

            if !model.query.isEmpty {
                Button {
                    model.query = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 12))
                        .foregroundStyle(.tertiary)
                }
                .buttonStyle(.plain)
            } else {
                Text("⌥V")
                    .font(.system(size: 10.5, weight: .medium, design: .rounded))
                    .foregroundStyle(.quaternary)
            }
        }
        .padding(.horizontal, 13)
        .padding(.top, 2)
        .padding(.bottom, 8)
    }

    private var filterBar: some View {
        HStack(spacing: 2) {
            ForEach(ClipFilter.allCases) { tab in
                let active = model.filter == tab
                Button {
                    model.filter = tab
                    model.selectedIndex = 0
                } label: {
                    Text(tab.rawValue)
                        .font(.system(size: 11.5, weight: active ? .medium : .regular))
                        .foregroundStyle(active ? Color.primary : Color.secondary)
                        .padding(.horizontal, 9)
                        .padding(.vertical, 4)
                        .background(
                            active ? Color.primary.opacity(0.10) : Color.clear,
                            in: RoundedRectangle(cornerRadius: 6, style: .continuous)
                        )
                }
                .buttonStyle(.plain)
            }
            WindowDragArea()
                .frame(maxWidth: .infinity, maxHeight: 24)
        }
        .padding(.horizontal, 9)
        .padding(.bottom, 8)
    }

    private var contentList: some View {
        Group {
            if model.items.isEmpty {
                VStack(spacing: 6) {
                    Image(systemName: model.filter == .pinned ? "pin.slash" : "tray")
                        .font(.system(size: 20, weight: .ultraLight))
                        .foregroundStyle(.tertiary)
                    Text(emptyMessage)
                        .font(.system(size: 12))
                        .foregroundStyle(.tertiary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(spacing: 2) {
                            ForEach(Array(model.items.enumerated()), id: \.element.id) { index, item in
                                ClipRowView(
                                    item: item,
                                    index: index,
                                    isSelected: index == model.selectedIndex,
                                    isHovered: hoveredID == item.id,
                                    isExtractingText: model.isExtractingText,
                                    onSelect: {
                                        model.selectedIndex = index
                                        model.pasteAt(index)
                                    },
                                    onTogglePin: { model.togglePin(item) },
                                    onDelete: { model.delete(item) },
                                    onExtractText: item.kind == .image ? { model.onExtractText?(item) } : nil
                                )
                                .id(item.id)
                                .onHover { inside in
                                    hoveredID = inside ? item.id : (hoveredID == item.id ? nil : hoveredID)
                                    if inside {
                                        model.selectedIndex = index
                                    }
                                }
                            }
                        }
                        .padding(.horizontal, 6)
                        .padding(.vertical, 5)
                    }
                    .onChange(of: model.keyboardScrollTrigger) { _, _ in
                        if model.items.indices.contains(model.selectedIndex) {
                            withAnimation(.easeOut(duration: 0.08)) {
                                proxy.scrollTo(model.items[model.selectedIndex].id, anchor: .center)
                            }
                        }
                    }
                }
            }
        }
    }

    private var emptyMessage: String {
        if !model.query.isEmpty { return "No matches for \"\(model.query)\"" }
        switch model.filter {
        case .all: return "Copy text or images to start"
        case .pinned: return "Nothing pinned yet"
        case .images: return "No images yet"
        case .links: return "No links yet"
        case .code: return "No code snippets yet"
        }
    }

    private func fullPreviewView(for item: ClipItem) -> some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Button {
                    model.previewItem = nil
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "chevron.left")
                            .font(.system(size: 11, weight: .semibold))
                        Text("Back")
                            .font(.system(size: 12, weight: .medium))
                    }
                    .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)

                Spacer()

                if item.kind == .image {
                    Button {
                        model.onExtractText?(item)
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "text.viewfinder")
                                .font(.system(size: 10.5))
                            Text(model.isExtractingText ? "Scanning…" : "Copy Text")
                                .font(.system(size: 11.5, weight: .medium))
                        }
                        .foregroundStyle(.primary)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3.5)
                        .background(Color.primary.opacity(0.08), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                    }
                    .buttonStyle(.plain)
                    .disabled(model.isExtractingText)
                    .help("Extract text from image (T or ⌘T)")
                } else {
                    if !item.sourceApp.isEmpty {
                        Text(item.sourceApp)
                            .font(.system(size: 11))
                            .foregroundStyle(.tertiary)
                    }
                    Text("\(item.textContent?.count ?? 0) chars")
                        .font(.system(size: 11))
                        .foregroundStyle(.tertiary)
                }

                Button {
                    model.onPaste?(item)
                } label: {
                    Text("Paste")
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(.primary)
                        .padding(.horizontal, 9)
                        .padding(.vertical, 3.5)
                        .background(Color.primary.opacity(0.12), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 12)
            .padding(.top, 2)
            .padding(.bottom, 8)

            Divider().opacity(0.28)

            ScrollView {
                if item.kind == .image {
                    if let path = item.imagePath, let nsImage = ImageThumbCache.shared.image(at: path) {
                        VStack(spacing: 8) {
                            Image(nsImage: nsImage)
                                .resizable()
                                .aspectRatio(contentMode: .fit)
                                .frame(maxWidth: .infinity)
                                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))

                            Text([item.sourceApp.isEmpty ? nil : item.sourceApp, "\(String(item.imageWidth))×\(String(item.imageHeight))", item.formattedSize].compactMap { $0 }.joined(separator: " · "))
                                .font(.system(size: 11))
                                .foregroundStyle(.tertiary)
                        }
                        .padding(12)
                    } else {
                        Text("Image file not available")
                            .font(.system(size: 12))
                            .foregroundStyle(.tertiary)
                            .padding(24)
                    }
                } else {
                    Text(item.textContent ?? "")
                        .font(item.kind == .code ? .system(size: 11.5, design: .monospaced) : .system(size: 12.5))
                        .foregroundStyle(.primary)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(12)
                }
            }
        }
    }

    private var footerBar: some View {
        HStack {
            Spacer()
            Button {
                PasteEngine.requestAccessibilityPermission()
            } label: {
                HStack(spacing: 5) {
                    Circle()
                        .fill(Color.orange)
                        .frame(width: 6, height: 6)
                    Text("Allow Auto-Paste")
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(.secondary)
                }
            }
            .buttonStyle(.plain)
            .help("Grant macOS Accessibility permission once for instant auto-paste")
            Spacer()
        }
        .padding(.vertical, 6)
    }
}

private struct ClipRowView: View {
    let item: ClipItem
    let index: Int
    let isSelected: Bool
    let isHovered: Bool
    let isExtractingText: Bool
    let onSelect: () -> Void
    let onTogglePin: () -> Void
    let onDelete: () -> Void
    let onExtractText: (() -> Void)?

    var body: some View {
        Group {
            if item.kind == .image {
                imageRowBody
            } else {
                textRowBody
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .fill(isSelected ? Color.primary.opacity(0.095) : Color.clear)
        )
        .contentShape(Rectangle())
        .onTapGesture(perform: onSelect)
    }

    private var imageRowBody: some View {
        HStack(alignment: .center, spacing: 10) {
            if let nsImage = loadThumbnail() {
                Image(nsImage: nsImage)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
                    .frame(width: 68, height: 44)
                    .clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 5, style: .continuous)
                            .strokeBorder(Color.primary.opacity(0.12), lineWidth: 0.5)
                    )
            } else {
                Image(systemName: "photo")
                    .font(.system(size: 14, weight: .light))
                    .foregroundStyle(.tertiary)
                    .frame(width: 68, height: 44)
                    .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 5, style: .continuous))
            }

            VStack(alignment: .leading, spacing: 3) {
                Text("\(String(item.imageWidth))×\(String(item.imageHeight)) · \(item.formattedSize)")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.primary)
                    .lineLimit(1)

                HStack(spacing: 5) {
                    if item.isPinned {
                        Image(systemName: "pin.fill")
                            .font(.system(size: 8.5))
                            .foregroundStyle(.secondary)
                    }
                    if !item.sourceApp.isEmpty {
                        Text(item.sourceApp)
                            .font(.system(size: 10.5))
                            .foregroundStyle(.tertiary)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 4)
                    Text(item.relativeTime)
                        .font(.system(size: 10))
                        .foregroundStyle(.quaternary)
                }
            }

            if isHovered || isSelected {
                actionButtons
            } else if index < 9 {
                Text("⌘\(index + 1)")
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(.quaternary)
                    .frame(width: 22, alignment: .trailing)
            }
        }
    }

    private func loadThumbnail() -> NSImage? {
        if let thumb = item.thumbPath, let img = ImageThumbCache.shared.image(at: thumb) {
            return img
        }
        if let full = item.imagePath, let img = ImageThumbCache.shared.image(at: full) {
            return img
        }
        return nil
    }

    private var textRowBody: some View {
        HStack(alignment: .top, spacing: 8) {
            if item.kind == .color, let nsColor = item.parsedColor {
                RoundedRectangle(cornerRadius: 4, style: .continuous)
                    .fill(Color(nsColor: nsColor))
                    .frame(width: 16, height: 16)
                    .overlay(
                        RoundedRectangle(cornerRadius: 4, style: .continuous)
                            .strokeBorder(Color.primary.opacity(0.18), lineWidth: 0.75)
                    )
                    .padding(.top, 1)
            }

            VStack(alignment: .leading, spacing: 4) {
                contentPreview

                HStack(spacing: 5) {
                    if item.isPinned {
                        Image(systemName: "pin.fill")
                            .font(.system(size: 8.5))
                            .foregroundStyle(.secondary)
                    }
                    if !item.sourceApp.isEmpty {
                        Text(item.sourceApp)
                            .font(.system(size: 10.5))
                            .foregroundStyle(.tertiary)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 4)
                    Text(item.relativeTime)
                        .font(.system(size: 10))
                        .foregroundStyle(.quaternary)
                }
            }

            if isHovered || isSelected {
                actionButtons
            } else if index < 9 {
                Text("⌘\(index + 1)")
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(.quaternary)
                    .frame(width: 22, alignment: .trailing)
            }
        }
    }

    private var actionButtons: some View {
        HStack(spacing: 2) {
            if let onExtractText {
                Button(action: onExtractText) {
                    Image(systemName: "text.viewfinder")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .opacity(isExtractingText ? 0.4 : 1)
                        .frame(width: 22, height: 22)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(isExtractingText)
                .help("Copy Text (⌘T)")
            }

            Button(action: onTogglePin) {
                Image(systemName: item.isPinned ? "pin.fill" : "pin")
                    .font(.system(size: 11))
                    .foregroundStyle(item.isPinned ? Color.primary : Color.secondary)
                    .frame(width: 22, height: 22)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(item.isPinned ? "Unpin (⌘P)" : "Pin (⌘P)")

            Button(action: onDelete) {
                Image(systemName: "trash")
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
                    .frame(width: 22, height: 22)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Delete (⌘⌫)")
        }
    }

    @ViewBuilder
    private var contentPreview: some View {
        switch item.kind {
        case .code:
            Text(item.previewText)
                .font(.system(size: 11.5, design: .monospaced))
                .foregroundStyle(.primary)
                .lineLimit(3)
        case .color:
            Text(item.previewText.uppercased())
                .font(.system(size: 12.5, weight: .medium, design: .monospaced))
                .foregroundStyle(.primary)
                .lineLimit(1)
        default:
            Text(item.previewText)
                .font(.system(size: 12.5))
                .foregroundStyle(.primary)
                .lineLimit(3)
        }
    }
}
