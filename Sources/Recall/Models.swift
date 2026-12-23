import AppKit
import Foundation

enum ClipKind: String, CaseIterable, Codable {
    case text
    case image
    case link
    case code
    case color
}

enum ClipFilter: String, CaseIterable, Identifiable {
    case all = "All"
    case pinned = "Pinned"
    case images = "Images"
    case links = "Links"
    case code = "Code"

    var id: String { rawValue }
}

struct ClipItem: Identifiable, Equatable {
    let id: Int64
    let kind: ClipKind
    let textContent: String?
    let imagePath: String?
    let thumbPath: String?
    let imageWidth: Int
    let imageHeight: Int
    let imageBytes: Int
    let sourceApp: String
    let contentHash: String
    var isPinned: Bool
    let createdAt: Date
    var updatedAt: Date

    var previewText: String {
        guard let text = textContent else {
            return "Image \(imageWidth)×\(imageHeight)"
        }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return "(empty)" }
        return trimmed
    }

    var formattedSize: String {
        guard imageBytes > 0 else { return "" }
        let kb = Double(imageBytes) / 1024.0
        if kb < 1024.0 {
            return String(format: "%.0f KB", kb)
        }
        return String(format: "%.1f MB", kb / 1024.0)
    }

    var relativeTime: String {
        let seconds = Int(Date().timeIntervalSince(updatedAt))
        if seconds < 10 { return "now" }
        if seconds < 60 { return "\(seconds)s" }
        let minutes = seconds / 60
        if minutes < 60 { return "\(minutes)m" }
        let hours = minutes / 60
        if hours < 24 { return "\(hours)h" }
        let days = hours / 24
        return "\(days)d"
    }

    var parsedColor: NSColor? {
        guard kind == .color, let raw = textContent?.trimmingCharacters(in: .whitespacesAndNewlines) else {
            return nil
        }
        return ClipClassifier.parseHexColor(raw)
    }
}

enum ClipClassifier {
    static func classify(text: String) -> ClipKind {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return .text }

        if parseHexColor(trimmed) != nil {
            return .color
        }

        if !trimmed.contains("\n"),
           !trimmed.contains(" "),
           let url = URL(string: trimmed),
           let scheme = url.scheme?.lowercased(),
           (scheme == "http" || scheme == "https"),
           url.host != nil {
            return .link
        }

        if looksLikeCode(trimmed) {
            return .code
        }

        return .text
    }

    static func parseHexColor(_ s: String) -> NSColor? {
        var hex = s
        if hex.hasPrefix("#") {
            hex.removeFirst()
        } else {
            return nil
        }
        guard hex.count == 6 || hex.count == 3 else { return nil }
        if hex.count == 3 {
            hex = hex.map { "\($0)\($0)" }.joined()
        }
        guard let value = UInt64(hex, radix: 16) else { return nil }
        let r = CGFloat((value >> 16) & 0xFF) / 255.0
        let g = CGFloat((value >> 8) & 0xFF) / 255.0
        let b = CGFloat(value & 0xFF) / 255.0
        return NSColor(srgbRed: r, green: g, blue: b, alpha: 1.0)
    }

    private static func looksLikeCode(_ s: String) -> Bool {
        let indicators = [
            "func ", "fn ", "def ", "const ", "let ", "var ", "import ",
            "return ", "class ", "struct ", "enum ", "SELECT ", "FROM ",
            "=>", "->", "==", "!=", "&&", "||", "{\n", "}\n", "();"
        ]
        var hits = 0
        for token in indicators where s.contains(token) {
            hits += 1
            if hits >= 2 { return true }
        }
        if s.contains("\n") && (s.contains("{") && s.contains("}")) {
            return true
        }
        return false
    }
}
