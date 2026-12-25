import Darwin
import Foundation
import SQLite3

/// The application shares one database across chats. A row selection is valid only for
/// the exact closed database observed at scan time. Never treat the file as reclaimable.
public struct OllamaStoreSnapshot: Codable, Hashable, Sendable {
    private let path: String
    private let device: dev_t
    private let inode: ino_t
    private let size: off_t
    private let modified: [Int]
    private let changed: [Int]

    static func capture(_ url: URL, home: URL) -> Self? {
        guard let rootPath = LocalTranscriptScope.resolved(home.path) else { return nil }
        let root = URL(fileURLWithPath: rootPath).appending(path: "Library/Application Support/Ollama")
        guard url.path == root.appending(path: "db.sqlite").path,
              LocalTranscriptScope.isCanonical(url.path), AgentStoreDirectory.hasNoSidecars(url.path),
              let info = AgentStoreDirectory(root)?.entry("db.sqlite", type: S_IFREG),
              info.st_uid == geteuid(), info.st_nlink == 1 else { return nil }
        return Self(path: url.path, device: info.st_dev, inode: info.st_ino, size: info.st_size,
                    modified: [info.st_mtimespec.tv_sec, info.st_mtimespec.tv_nsec],
                    changed: [info.st_ctimespec.tv_sec, info.st_ctimespec.tv_nsec])
    }

    public func matches(_ family: AgentStorageThreadFamily, home: URL = StorageReadScope.home) -> Bool {
        owns(family) && Self.capture(URL(fileURLWithPath: path), home: home) == self
    }

    private func owns(_ family: AgentStorageThreadFamily) -> Bool {
        family.provider == .ollama && family.ollamaSnapshot == self && family.sourceID == "ollama.desktop"
            && family.sourceKind == .localChats && family.path == path
            && family.sourcePath == URL(fileURLWithPath: path).deletingLastPathComponent().path
            && family.subagents.isEmpty && family.cleanupArtifacts.isEmpty
            && !family.nativeThreadID.isEmpty && !family.nativeThreadID.utf8.contains(0)
    }

    public func supportsDeletion(home: URL = StorageReadScope.home) -> Bool {
        guard Self.capture(URL(fileURLWithPath: path), home: home) == self else { return false }
        let url = URL(fileURLWithPath: path).absoluteString + "?immutable=1"
        return accessStore(url, flags: SQLITE_OPEN_READONLY | SQLITE_OPEN_URI) { db in
            compatible(db) && Self.capture(URL(fileURLWithPath: path), home: home) == self
        }
    }

    /// Called once per confirmed batch after the activity check. Foreign keys, schema
    /// and selection are verified again under the writer lock. No images or models are touched.
    public func delete(_ families: [AgentStorageThreadFamily], home: URL = StorageReadScope.home) -> Bool {
        guard !StorageReadScope.isReadOnly, !families.isEmpty,
              families.allSatisfy(owns),
              Set(families.map(\.nativeThreadID)).count == families.count, supportsDeletion(home: home) else { return false }
        return accessStore(path, flags: SQLITE_OPEN_READWRITE) { db in
            func run(_ sql: String) -> Bool { sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK }
            guard run("PRAGMA foreign_keys=ON"), run("BEGIN EXCLUSIVE") else { return false }
            defer { if sqlite3_get_autocommit(db) == 0 { _ = run("ROLLBACK") } }
            var info = stat()
            guard lstat(path, &info) == 0, info.st_dev == device, info.st_ino == inode, info.st_nlink == 1,
                  info.st_size == size, modified == [info.st_mtimespec.tv_sec, info.st_mtimespec.tv_nsec],
                  changed == [info.st_ctimespec.tv_sec, info.st_ctimespec.tv_nsec],
                  scalar(db, "PRAGMA foreign_keys") == 1, compatible(db) else { return false }
            var statement: OpaquePointer?
            let sql = "DELETE FROM chats WHERE id = ? COLLATE BINARY AND EXISTS (SELECT 1 FROM messages WHERE chat_id = chats.id)"
            guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK, let statement else { return false }
            defer { sqlite3_finalize(statement) }
            for family in families {
                guard !Task.isCancelled, sqlite3_reset(statement) == SQLITE_OK,
                      sqlite3_bind_text(statement, 1, family.nativeThreadID, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self)) == SQLITE_OK,
                      sqlite3_step(statement) == SQLITE_DONE, sqlite3_changes(db) == 1 else { return false }
            }
            return scalar(db, "SELECT count(*) FROM pragma_foreign_key_check") == 0 && !Task.isCancelled && run("COMMIT")
        }
    }

    private func accessStore(_ name: String, flags: Int32, perform: (OpaquePointer) -> Bool) -> Bool {
        var pointer: OpaquePointer?
        let result = sqlite3_open_v2(name, &pointer, flags | SQLITE_OPEN_NOFOLLOW | SQLITE_OPEN_FULLMUTEX, nil)
        guard let db = pointer else { return false }
        defer { sqlite3_close_v2(db) }
        guard result == SQLITE_OK, sqlite3_exec(db, "PRAGMA trusted_schema=OFF", nil, nil, nil) == SQLITE_OK else { return false }
        return perform(db)
    }

    private func scalar(_ db: OpaquePointer, _ sql: String) -> Int64? {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK, let statement else { return nil }
        defer { sqlite3_finalize(statement) }
        guard sqlite3_step(statement) == SQLITE_ROW else { return nil }
        return sqlite3_column_int64(statement, 0)
    }

    private func compatible(_ db: OpaquePointer) -> Bool {
        // Only Ollama's known cascade graph is supported; reject extensions that could
        // silently modify any additional data on deletion.
        let unexpected = """
        SELECT count(*) FROM sqlite_schema WHERE type IN ('view','trigger') OR
            (type='table' AND (name NOT IN ('settings','users','chats','messages','attachments','tool_calls','sqlite_sequence','sqlite_stat1','sqlite_stat4')
             OR upper(sql) LIKE '%VIRTUAL%' OR upper(sql) LIKE '%COLLATE%'))
        """
        let relations = """
        SELECT count(*) FROM sqlite_schema s, pragma_foreign_key_list(s.name) f
        WHERE s.type='table' AND NOT coalesce((f.on_delete='CASCADE' AND f."to"='id' AND
            ((s.name='messages' AND f."from"='chat_id' AND f."table"='chats') OR
            (s.name IN ('attachments','tool_calls') AND f."from"='message_id' AND f."table"='messages'))), 0)
        """
        guard scalar(db, unexpected) == 0, scalar(db, relations) == 0,
              scalar(db, "SELECT count(*) FROM pragma_table_info('chats') WHERE name='id' AND pk=1 AND upper(type)='TEXT'") == 1,
              scalar(db, "SELECT count(*) FROM pragma_table_info('messages') WHERE name='id' AND pk=1 AND upper(type)='INTEGER'") == 1,
              scalar(db, "SELECT count(*) FROM settings WHERE id=1 AND schema_version BETWEEN 2 AND 19") == 1,
              scalar(db, "SELECT count(*) FROM pragma_foreign_key_list('messages')") == 1 else { return false }
        for table in ["attachments", "tool_calls"] {
            guard let count = scalar(db, "SELECT count(*) FROM sqlite_schema WHERE type='table' AND name='\(table)'"),
                  scalar(db, "SELECT count(*) FROM pragma_foreign_key_list('\(table)')") == count else { return false }
        }
        return true
    }
}
