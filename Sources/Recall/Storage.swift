import AppKit
import CryptoKit
import Foundation
import ImageIO
import SQLite3

final class ClipStore {
    private var db: OpaquePointer?
    private let queue = DispatchQueue(label: "com.recall.clipstore", qos: .userInitiated)
    let baseDir: URL
    let imagesDir: URL

    private let maxTextBytes = 2 * 1024 * 1024      // 2 MB
    private let maxImageBytes = 25 * 1024 * 1024    // 25 MB

    static let textLimitKey = "recall.maxUnpinnedText"
    static let imageLimitKey = "recall.maxUnpinnedImages"

    var maxUnpinnedText: Int {
        get {
            let v = UserDefaults.standard.integer(forKey: Self.textLimitKey)
            return v > 0 ? v : 5000
        }
        set {
            UserDefaults.standard.set(newValue, forKey: Self.textLimitKey)
            queue.async { [weak self] in self?.pruneIfNeededUnlocked() }
        }
    }

    var maxUnpinnedImages: Int {
        get {
            let v = UserDefaults.standard.integer(forKey: Self.imageLimitKey)
            return v > 0 ? v : 100
        }
        set {
            UserDefaults.standard.set(newValue, forKey: Self.imageLimitKey)
            queue.async { [weak self] in self?.pruneIfNeededUnlocked() }
        }
    }

    init() {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        self.baseDir = appSupport.appendingPathComponent("Recall", isDirectory: true)
        self.imagesDir = baseDir.appendingPathComponent("images", isDirectory: true)

        try? FileManager.default.createDirectory(at: imagesDir, withIntermediateDirectories: true)

        let dbURL = baseDir.appendingPathComponent("recall.sqlite")
        if sqlite3_open(dbURL.path, &db) == SQLITE_OK {
            sqlite3_busy_timeout(db, 3000)
            execUnlocked("PRAGMA journal_mode = WAL;")
            execUnlocked("PRAGMA synchronous = NORMAL;")
            execUnlocked("PRAGMA foreign_keys = ON;")
            createSchemaUnlocked()
        } else {
            if let db { sqlite3_close(db) }
            self.db = nil
        }
    }

    deinit {
        if let db { sqlite3_close(db) }
    }

    private func createSchemaUnlocked() {
        let sql = """
        CREATE TABLE IF NOT EXISTS clips (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            kind TEXT NOT NULL,
            text_content TEXT,
            image_path TEXT,
            thumb_path TEXT,
            image_width INTEGER NOT NULL DEFAULT 0,
            image_height INTEGER NOT NULL DEFAULT 0,
            image_bytes INTEGER NOT NULL DEFAULT 0,
            source_app TEXT NOT NULL DEFAULT '',
            content_hash TEXT NOT NULL UNIQUE,
            is_pinned INTEGER NOT NULL DEFAULT 0,
            created_at REAL NOT NULL,
            updated_at REAL NOT NULL
        );
        CREATE INDEX IF NOT EXISTS idx_clips_order ON clips (is_pinned DESC, updated_at DESC);
        CREATE INDEX IF NOT EXISTS idx_clips_kind ON clips (kind);
        """
        execUnlocked(sql)
    }

    private func execUnlocked(_ sql: String) {
        guard let db else { return }
        sqlite3_exec(db, sql, nil, nil, nil)
    }

    static func sha256Hex(_ data: Data) -> String {
        let digest = SHA256.hash(data: data)
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    func saveTextAsync(_ text: String, sourceApp: String, completion: @escaping () -> Void) {
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        queue.async { [weak self] in
            guard let self else { return }
            guard let data = text.data(using: .utf8), data.count <= self.maxTextBytes else { return }
            let hash = Self.sha256Hex(data)
            let now = Date().timeIntervalSince1970
            let kind = ClipClassifier.classify(text: text).rawValue

            if self.bumpIfExistsUnlocked(hash: hash, now: now, sourceApp: sourceApp) {
                DispatchQueue.main.async(execute: completion)
                return
            }

            let sql = """
            INSERT INTO clips (kind, text_content, source_app, content_hash, is_pinned, created_at, updated_at)
            VALUES (?, ?, ?, ?, 0, ?, ?);
            """
            var stmt: OpaquePointer?
            guard let db = self.db, sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return }
            defer { sqlite3_finalize(stmt) }

            self.bindText(stmt, 1, kind)
            self.bindText(stmt, 2, text)
            self.bindText(stmt, 3, sourceApp)
            self.bindText(stmt, 4, hash)
            sqlite3_bind_double(stmt, 5, now)
            sqlite3_bind_double(stmt, 6, now)
            guard sqlite3_step(stmt) == SQLITE_DONE else { return }

            self.pruneIfNeededUnlocked()
            DispatchQueue.main.async(execute: completion)
        }
    }

    func saveImageAsync(rawData: Data, isTIFF: Bool, sourceApp: String, completion: @escaping () -> Void) {
        guard !rawData.isEmpty, rawData.count <= maxImageBytes else { return }
        queue.async { [weak self] in
            guard let self else { return }

            let pngData: Data
            let width: Int
            let height: Int

            if isTIFF {
                guard let rep = NSBitmapImageRep(data: rawData),
                      let encoded = rep.representation(using: .png, properties: [:]),
                      encoded.count <= self.maxImageBytes else { return }
                pngData = encoded
                width = rep.pixelsWide
                height = rep.pixelsHigh
            } else {
                guard let source = CGImageSourceCreateWithData(rawData as CFData, nil),
                      let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
                      let pw = props[kCGImagePropertyPixelWidth] as? Int,
                      let ph = props[kCGImagePropertyPixelHeight] as? Int,
                      pw > 0, ph > 0 else { return }
                pngData = rawData
                width = pw
                height = ph
            }

            let hash = Self.sha256Hex(pngData)
            let now = Date().timeIntervalSince1970

            if self.bumpIfExistsUnlocked(hash: hash, now: now, sourceApp: sourceApp) {
                DispatchQueue.main.async(execute: completion)
                return
            }

            let imageURL = self.imagesDir.appendingPathComponent("\(hash).png")
            let thumbURL = self.imagesDir.appendingPathComponent("\(hash)_thumb.png")

            do {
                try pngData.write(to: imageURL, options: .atomic)
                if let thumbData = Self.makeThumbnailPNG(from: pngData, maxPixelSize: 280) {
                    try thumbData.write(to: thumbURL, options: .atomic)
                }
            } catch {
                try? FileManager.default.removeItem(at: imageURL)
                try? FileManager.default.removeItem(at: thumbURL)
                return
            }

            let sql = """
            INSERT INTO clips (kind, image_path, thumb_path, image_width, image_height, image_bytes, source_app, content_hash, is_pinned, created_at, updated_at)
            VALUES ('image', ?, ?, ?, ?, ?, ?, ?, 0, ?, ?);
            """
            var stmt: OpaquePointer?
            guard let db = self.db, sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
                try? FileManager.default.removeItem(at: imageURL)
                try? FileManager.default.removeItem(at: thumbURL)
                return
            }
            defer { sqlite3_finalize(stmt) }

            let resolvedThumb = FileManager.default.fileExists(atPath: thumbURL.path) ? thumbURL.path : imageURL.path
            self.bindText(stmt, 1, imageURL.path)
            self.bindText(stmt, 2, resolvedThumb)
            sqlite3_bind_int(stmt, 3, Int32(width))
            sqlite3_bind_int(stmt, 4, Int32(height))
            sqlite3_bind_int(stmt, 5, Int32(pngData.count))
            self.bindText(stmt, 6, sourceApp)
            self.bindText(stmt, 7, hash)
            sqlite3_bind_double(stmt, 8, now)
            sqlite3_bind_double(stmt, 9, now)

            if sqlite3_step(stmt) != SQLITE_DONE {
                try? FileManager.default.removeItem(at: imageURL)
                try? FileManager.default.removeItem(at: thumbURL)
                return
            }

            self.pruneIfNeededUnlocked()
            DispatchQueue.main.async(execute: completion)
        }
    }

    private func bumpIfExistsUnlocked(hash: String, now: Double, sourceApp: String) -> Bool {
        let sql = "UPDATE clips SET updated_at = ?, source_app = CASE WHEN ? != '' THEN ? ELSE source_app END WHERE content_hash = ?;"
        var stmt: OpaquePointer?
        guard let db, sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return false }
        defer { sqlite3_finalize(stmt) }

        sqlite3_bind_double(stmt, 1, now)
        bindText(stmt, 2, sourceApp)
        bindText(stmt, 3, sourceApp)
        bindText(stmt, 4, hash)
        sqlite3_step(stmt)
        return sqlite3_changes(db) > 0
    }

    func fetch(filter: ClipFilter, query: String, limit: Int = 200) -> [ClipItem] {
        queue.sync {
            fetchUnlocked(filter: filter, query: query, limit: limit)
        }
    }

    private func fetchUnlocked(filter: ClipFilter, query: String, limit: Int) -> [ClipItem] {
        guard let db else { return [] }
        var clauses: [String] = []
        var bindStrings: [String] = []

        switch filter {
        case .all: break
        case .pinned: clauses.append("is_pinned = 1")
        case .images: clauses.append("kind = 'image'")
        case .links: clauses.append("kind = 'link'")
        case .code: clauses.append("kind = 'code'")
        }

        let trimmedQuery = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedQuery.isEmpty {
            let tokens = trimmedQuery.split(whereSeparator: { $0.isWhitespace }).map(String.init)
            for token in tokens {
                let escaped = Self.escapeLike(token)
                let pattern = "%\(escaped)%"
                clauses.append("(text_content LIKE ? ESCAPE '\\' COLLATE NOCASE OR source_app LIKE ? ESCAPE '\\' COLLATE NOCASE OR kind LIKE ? ESCAPE '\\' COLLATE NOCASE)")
                bindStrings.append(contentsOf: [pattern, pattern, pattern])
            }
        }

        let whereClause = clauses.isEmpty ? "" : "WHERE " + clauses.joined(separator: " AND ")
        let sql = """
        SELECT id, kind, text_content, image_path, thumb_path, image_width, image_height, image_bytes,
               source_app, content_hash, is_pinned, created_at, updated_at
        FROM clips
        \(whereClause)
        ORDER BY is_pinned DESC, updated_at DESC
        LIMIT ?;
        """

        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return [] }
        defer { sqlite3_finalize(stmt) }

        for (index, value) in bindStrings.enumerated() {
            bindText(stmt, Int32(index + 1), value)
        }
        sqlite3_bind_int(stmt, Int32(bindStrings.count + 1), Int32(limit))

        var items: [ClipItem] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            let id = sqlite3_column_int64(stmt, 0)
            let kindStr = readText(stmt, 1) ?? "text"
            let kind = ClipKind(rawValue: kindStr) ?? .text
            let textContent = readText(stmt, 2)
            let imagePath = readText(stmt, 3)
            let thumbPath = readText(stmt, 4)
            let width = Int(sqlite3_column_int(stmt, 5))
            let height = Int(sqlite3_column_int(stmt, 6))
            let bytes = Int(sqlite3_column_int(stmt, 7))
            let sourceApp = readText(stmt, 8) ?? ""
            let hash = readText(stmt, 9) ?? ""
            let isPinned = sqlite3_column_int(stmt, 10) != 0
            let createdAt = Date(timeIntervalSince1970: sqlite3_column_double(stmt, 11))
            let updatedAt = Date(timeIntervalSince1970: sqlite3_column_double(stmt, 12))

            items.append(ClipItem(
                id: id,
                kind: kind,
                textContent: textContent,
                imagePath: imagePath,
                thumbPath: thumbPath,
                imageWidth: width,
                imageHeight: height,
                imageBytes: bytes,
                sourceApp: sourceApp,
                contentHash: hash,
                isPinned: isPinned,
                createdAt: createdAt,
                updatedAt: updatedAt
            ))
        }
        return items
    }

    func togglePin(id: Int64) {
        queue.sync {
            let sql = "UPDATE clips SET is_pinned = CASE WHEN is_pinned = 1 THEN 0 ELSE 1 END WHERE id = ?;"
            var stmt: OpaquePointer?
            guard let db, sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return }
            defer { sqlite3_finalize(stmt) }
            sqlite3_bind_int64(stmt, 1, id)
            sqlite3_step(stmt)
        }
    }

    func touch(id: Int64) {
        queue.async { [weak self] in
            guard let self, let db = self.db else { return }
            let sql = "UPDATE clips SET updated_at = ? WHERE id = ?;"
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return }
            defer { sqlite3_finalize(stmt) }
            sqlite3_bind_double(stmt, 1, Date().timeIntervalSince1970)
            sqlite3_bind_int64(stmt, 2, id)
            sqlite3_step(stmt)
        }
    }

    func delete(item: ClipItem) {
        queue.sync {
            let sql = "DELETE FROM clips WHERE id = ?;"
            var stmt: OpaquePointer?
            guard let db, sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return }
            defer { sqlite3_finalize(stmt) }
            sqlite3_bind_int64(stmt, 1, item.id)
            sqlite3_step(stmt)
        }
        if let p = item.imagePath { try? FileManager.default.removeItem(atPath: p) }
        if let t = item.thumbPath { try? FileManager.default.removeItem(atPath: t) }
    }

    func clearUnpinned(kind: ClipKind? = nil) {
        let pathsToRemove: [String] = queue.sync {
            guard let db else { return [] }
            var paths: [String] = []
            let filterSQL = kind.map { "AND kind = '\($0.rawValue)'" } ?? ""
            let selectSQL = "SELECT image_path, thumb_path FROM clips WHERE is_pinned = 0 \(filterSQL) AND (image_path IS NOT NULL OR thumb_path IS NOT NULL);"
            var stmt: OpaquePointer?
            if sqlite3_prepare_v2(db, selectSQL, -1, &stmt, nil) == SQLITE_OK {
                while sqlite3_step(stmt) == SQLITE_ROW {
                    if let p = readText(stmt, 0) { paths.append(p) }
                    if let t = readText(stmt, 1) { paths.append(t) }
                }
                sqlite3_finalize(stmt)
            }
            execUnlocked("DELETE FROM clips WHERE is_pinned = 0 \(filterSQL);")
            return paths
        }
        for path in pathsToRemove {
            try? FileManager.default.removeItem(atPath: path)
        }
    }

    private func pruneIfNeededUnlocked() {
        pruneGroupUnlocked(whereSQL: "is_pinned = 0 AND kind != 'image'", keep: maxUnpinnedText)
        pruneGroupUnlocked(whereSQL: "is_pinned = 0 AND kind = 'image'", keep: maxUnpinnedImages)
    }

    private func pruneGroupUnlocked(whereSQL: String, keep: Int) {
        guard let db else { return }
        let selectSQL = """
        SELECT id, image_path, thumb_path FROM clips
        WHERE \(whereSQL)
        ORDER BY updated_at DESC
        LIMIT -1 OFFSET \(keep);
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, selectSQL, -1, &stmt, nil) == SQLITE_OK else { return }
        var ids: [Int64] = []
        var paths: [String] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            ids.append(sqlite3_column_int64(stmt, 0))
            if let p = readText(stmt, 1) { paths.append(p) }
            if let t = readText(stmt, 2) { paths.append(t) }
        }
        sqlite3_finalize(stmt)

        guard !ids.isEmpty else { return }
        let idList = ids.map(String.init).joined(separator: ",")
        execUnlocked("DELETE FROM clips WHERE id IN (\(idList));")
        for path in paths {
            try? FileManager.default.removeItem(atPath: path)
        }
    }

    private static func escapeLike(_ token: String) -> String {
        token
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "%", with: "\\%")
            .replacingOccurrences(of: "_", with: "\\_")
    }

    private func bindText(_ stmt: OpaquePointer?, _ idx: Int32, _ value: String) {
        sqlite3_bind_text(stmt, idx, (value as NSString).utf8String, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
    }

    private func readText(_ stmt: OpaquePointer?, _ col: Int32) -> String? {
        guard let cStr = sqlite3_column_text(stmt, col) else { return nil }
        return String(cString: cStr)
    }

    private static func makeThumbnailPNG(from data: Data, maxPixelSize: Int) -> Data? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
            kCGImageSourceCreateThumbnailWithTransform: true
        ]
        guard let cgThumb = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
            return nil
        }
        let rep = NSBitmapImageRep(cgImage: cgThumb)
        return rep.representation(using: .png, properties: [:])
    }
}
