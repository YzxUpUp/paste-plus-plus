import Foundation
import SQLite3

// Only used on History's serial persistence queue. Each row stores one lossless
// Codable clip. Integer keys preserve copy order even when timestamps tie.
final class ClipStore: @unchecked Sendable {
    struct Snapshot: Sendable {
        var recent: [Clip] = []
        var favorites: [Clip] = []
    }

    private let legacy: URL
    private let primary: URL
    private let mirror: URL
    private let marker: URL
    private var db: OpaquePointer?
    private var failure: Error?
    private var loadedRevision = ""
    private let files = FileManager.default
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()
    private let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    init(file: URL) {
        legacy = file
        primary = file.deletingPathExtension().appendingPathExtension("sqlite3")
        mirror = primary.appendingPathExtension("backup")
        marker = primary.appendingPathExtension("migrated")
    }

    deinit { close() }
    private func close() {
        if let db { sqlite3_close_v2(db) }
        db = nil
    }

    private var error: NSError {
        NSError(domain: "Paste++.SQLite", code: Int(sqlite3_errcode(db)),
                userInfo: [NSLocalizedDescriptionKey: String(cString: sqlite3_errmsg(db))])
    }

    private func open(_ file: URL, create: Bool = false) throws {
        close()
        let flags = SQLITE_OPEN_READWRITE | (create ? SQLITE_OPEN_CREATE : 0)
        guard sqlite3_open_v2(file.path, &db, flags, nil) == SQLITE_OK else { throw error }
        sqlite3_busy_timeout(db, 2000)
    }

    private func execute(_ sql: String) throws {
        guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else { throw error }
    }

    private func statement<T>(_ sql: String, _ body: (OpaquePointer) throws -> T) throws -> T {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { throw error }
        defer { sqlite3_finalize(stmt) }
        return try body(stmt)
    }

    private func scalar(_ sql: String) throws -> String {
        try statement(sql) { stmt in
            guard sqlite3_step(stmt) == SQLITE_ROW, let value = sqlite3_column_text(stmt, 0) else { throw error }
            return String(cString: value)
        }
    }

    private func transaction(_ body: () throws -> Void) throws {
        try execute("BEGIN IMMEDIATE")
        do {
            try body()
            try execute("COMMIT")
        } catch {
            try? execute("ROLLBACK")
            throw error
        }
    }

    private func insert(_ clip: Clip, favorite: Bool, schema: String) throws {
        let data = try encoder.encode(clip)
        try statement("INSERT INTO \(schema).clips VALUES (?, ?, ?)") { stmt in
            guard sqlite3_bind_int64(stmt, 1, clip.rowID) == SQLITE_OK,
                  sqlite3_bind_int(stmt, 2, favorite ? 1 : 0) == SQLITE_OK,
                  data.withUnsafeBytes({ sqlite3_bind_blob(stmt, 3, $0.baseAddress, Int32($0.count), transient) }) == SQLITE_OK,
                  sqlite3_step(stmt) == SQLITE_DONE else { throw error }
        }
    }

    private func read() throws -> Snapshot {
        guard try scalar("PRAGMA user_version") == "1",
              try scalar("PRAGMA quick_check") == "ok" else { throw CocoaError(.fileReadCorruptFile) }
        return try statement("SELECT id, favorite, payload FROM clips ORDER BY id DESC") { stmt in
            var snapshot = Snapshot()
            while true {
                let result = sqlite3_step(stmt)
                if result == SQLITE_DONE { return snapshot }
                guard result == SQLITE_ROW, let bytes = sqlite3_column_blob(stmt, 2) else { throw error }
                let data = Data(bytes: bytes, count: Int(sqlite3_column_bytes(stmt, 2)))
                var clip = try decoder.decode(Clip.self, from: data)
                clip.rowID = sqlite3_column_int64(stmt, 0)
                if sqlite3_column_int(stmt, 1) == 1 { snapshot.favorites.append(clip) }
                else { snapshot.recent.append(clip) }
            }
        }
    }

    private func legacyClips(_ file: URL) throws -> [Clip] {
        do { return try decoder.decode([Clip].self, from: Data(contentsOf: file)) }
        catch let e as CocoaError where e.code == .fileReadNoSuchFile {
            guard !files.fileExists(atPath: file.appendingPathExtension("backup").path) else { throw e }
            return []
        }
    }

    private func migrate() throws {
        let recent = try legacyClips(legacy)
        let favorites = try legacyClips(legacy.deletingLastPathComponent().appendingPathComponent("favorites.json"))
        let temp = primary.appendingPathExtension(UUID().uuidString)
        defer { close(); try? files.removeItem(at: temp) }
        try open(temp, create: true)
        try execute("""
            PRAGMA auto_vacuum=FULL;
            PRAGMA user_version=1;
            CREATE TABLE clips(id INTEGER PRIMARY KEY, favorite INTEGER NOT NULL CHECK(favorite IN (0,1)), payload BLOB NOT NULL);
            CREATE TABLE metadata(revision TEXT NOT NULL);
            INSERT INTO metadata VALUES ('\(UUID().uuidString)');
            """)
        var id: Int64 = 0
        try transaction {
            for (entries, favorite) in [(recent, false), (favorites, true)] {
                var seen = Set<ClipKey>()
                for var clip in entries where seen.insert(ClipKey(clip.text)).inserted {
                    id += 1
                    clip.rowID = -id
                    try insert(clip, favorite: favorite, schema: "main")
                }
            }
        }
        let imported = try read()
        guard imported.recent.count + imported.favorites.count == id else { throw CocoaError(.fileReadCorruptFile) }
        close()
        try files.moveItem(at: temp, to: primary)
    }

    func load() throws -> Snapshot {
        close()
        failure = nil
        do {
            try files.createDirectory(at: primary.deletingLastPathComponent(), withIntermediateDirectories: true,
                                      attributes: [.posixPermissions: 0o700])
            if !files.fileExists(atPath: primary.path) {
                guard !files.fileExists(atPath: mirror.path), !files.fileExists(atPath: marker.path)
                else { throw CocoaError(.fileReadNoSuchFile) }
                try migrate()
            }
            try open(primary)
            let snapshot = try read()
            let revision = try scalar("SELECT revision FROM metadata")
            if !files.fileExists(atPath: marker.path) {
                try Data("1".utf8).write(to: marker, options: .withoutOverwriting)
            }
            if !files.fileExists(atPath: mirror.path) {
                let temp = mirror.appendingPathExtension(UUID().uuidString)
                defer { try? files.removeItem(at: temp) }
                try statement("VACUUM INTO ?") { stmt in
                    guard sqlite3_bind_text(stmt, 1, temp.path, -1, transient) == SQLITE_OK,
                          sqlite3_step(stmt) == SQLITE_DONE else { throw error }
                }
                try files.moveItem(at: temp, to: mirror)
            }
            try statement("ATTACH DATABASE ? AS mirror") { stmt in
                guard sqlite3_bind_text(stmt, 1, mirror.path, -1, transient) == SQLITE_OK,
                      sqlite3_step(stmt) == SQLITE_DONE else { throw error }
            }
            guard try scalar("SELECT revision FROM mirror.metadata") == revision,
                  try scalar("PRAGMA mirror.quick_check") == "ok" else { throw CocoaError(.fileReadCorruptFile) }
            // Attached rollback journals keep changes to both copies atomic.
            try execute("PRAGMA main.journal_mode=DELETE; PRAGMA mirror.journal_mode=DELETE; PRAGMA secure_delete=ON")
            loadedRevision = revision
            return snapshot
        } catch {
            close()
            throw error
        }
    }

    func apply(removing ids: [Int64], inserting clip: Clip? = nil, favorite: Bool = false) throws {
        if let failure { throw failure }
        guard db != nil else { throw CocoaError(.fileReadCorruptFile) }
        do {
            let revision = UUID().uuidString
            try transaction {
                guard try scalar("SELECT revision FROM metadata") == loadedRevision,
                      try scalar("SELECT revision FROM mirror.metadata") == loadedRevision else {
                    throw CocoaError(.fileWriteUnknown)
                }
                for schema in ["main", "mirror"] {
                    if !ids.isEmpty {
                        try statement("DELETE FROM \(schema).clips WHERE id=?") { stmt in
                            for id in ids {
                                sqlite3_reset(stmt)
                                guard sqlite3_bind_int64(stmt, 1, id) == SQLITE_OK,
                                      sqlite3_step(stmt) == SQLITE_DONE, sqlite3_changes(db) == 1 else { throw error }
                            }
                        }
                    }
                    if let clip { try insert(clip, favorite: favorite, schema: schema) }
                    try execute("UPDATE \(schema).metadata SET revision='\(revision)'")
                }
            }
            loadedRevision = revision
        } catch {
            failure = error
            throw error
        }
    }

    var hasDatabase: Bool {
        [primary, mirror, marker].contains { files.fileExists(atPath: $0.path) }
    }

    func rebuildMirror() throws {
        defer { close() }
        try open(primary)
        _ = try read()
        _ = try scalar("SELECT revision FROM metadata")
        close()
        let suffix = "damaged-" + UUID().uuidString
        for ext in ["-journal", "-wal", "-shm", ""] {
            let url = URL(fileURLWithPath: mirror.path + ext)
            if files.fileExists(atPath: url.path) {
                try files.moveItem(at: url, to: url.appendingPathExtension(suffix))
            }
        }
    }

    func recover(useBackup: Bool) throws {
        close()
        defer { close() }
        let suffix = "damaged-" + UUID().uuidString
        if hasDatabase {
            // Never discard a database containing favorites to create empty history.
            guard useBackup else { throw CocoaError(.fileReadCorruptFile) }
            try open(mirror)
            _ = try read()
            _ = try scalar("SELECT revision FROM metadata")
            close()
            let temp = primary.appendingPathExtension(UUID().uuidString)
            defer { try? files.removeItem(at: temp) }
            try files.copyItem(at: mirror, to: temp)
            for ext in ["-journal", "-wal", "-shm", ""] {
                let url = URL(fileURLWithPath: primary.path + ext)
                if files.fileExists(atPath: url.path) {
                    try files.moveItem(at: url, to: url.appendingPathExtension(suffix))
                }
            }
            try files.moveItem(at: temp, to: primary)
        } else {
            // A malformed favorites file must not lead to replacing healthy history.
            _ = try legacyClips(legacy.deletingLastPathComponent().appendingPathComponent("favorites.json"))
            let data = useBackup ? try Data(contentsOf: legacy.appendingPathExtension("backup")) : Data("[]".utf8)
            _ = try decoder.decode([Clip].self, from: data)
            if files.fileExists(atPath: legacy.path) {
                try files.copyItem(at: legacy, to: legacy.appendingPathExtension(suffix))
            }
            try data.write(to: legacy, options: .atomic)
        }
    }
}
