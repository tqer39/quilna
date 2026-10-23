import Foundation
import CSQLite

public enum GeneratedTextbookStoreError: Error, Equatable, Sendable, LocalizedError {
    case unavailable, corrupted, invalidVersion, conflictingVersion
    case unsupportedSchema(Int)

    public var errorDescription: String? {
        switch self {
        case .unavailable: "生成教材を保存・読込できません。保存先を確認して再試行してください。"
        case .corrupted: "生成教材の形式を確認できません。既存データは変更していません。"
        case .invalidVersion: "教材の版番号が不正です。"
        case .conflictingVersion: "同じ教材の版がすでに保存または更新されています。上書きはしませんでした。"
        case .unsupportedSchema: "未対応の形式の生成教材です。既存データは変更していません。"
        }
    }
}

/// A complete immutable version, including the exact source, draft and review
/// bytes. Question identity is (book UUID, version, question ID), matching history.
public struct GeneratedTextbookRecord: Sendable {
    private struct Payload: Codable {
        let schemaVersion: Int
        let bookID: UUID
        let version: Int
        let createdAt: Date
        let request: Data
        let draft: Data
        let review: Data
        let generator: GenerationInvocation
        let reviewer: GenerationInvocation
    }

    public let bookID: UUID
    public let version: Int
    public let createdAt: Date
    public let reviewed: ReviewedTextbookDraft
    public let data: Data
    public let digest: String
    public static let maximumBytes = 400_000

    public var textbook: Textbook {
        Textbook(id: bookID.uuidString, version: version, title: reviewed.candidate.draft.value.title,
                 sections: reviewed.candidate.draft.value.lessons.map(\.content))
    }

    public init(reviewed: ReviewedTextbookDraft, bookID: UUID = UUID(), version: Int = 1,
                createdAt: Date = Date()) throws {
        guard (1...Int(Int32.max)).contains(version), createdAt.timeIntervalSinceReferenceDate.isFinite else {
            throw GeneratedTextbookStoreError.invalidVersion
        }
        let payload = Payload(schemaVersion: 1, bookID: bookID, version: version, createdAt: createdAt,
                              request: reviewed.request.data, draft: reviewed.candidate.draft.data,
                              review: reviewed.reviewResponse.data, generator: reviewed.candidate.invocation,
                              reviewer: reviewed.reviewResponse.invocation)
        try self.init(data: GenerationEncoding.encode(payload))
    }

    public init(data: Data) throws {
        guard data.count <= Self.maximumBytes else { throw GenerationError.responseTooLarge }
        do {
            let payload = try GenerationEncoding.decode(Payload.self, from: data)
            guard payload.schemaVersion == 1, (1...Int(Int32.max)).contains(payload.version),
                  payload.createdAt.timeIntervalSinceReferenceDate.isFinite else {
                throw GeneratedTextbookStoreError.corrupted
            }
            let request = try PreparedGenerationRequest(data: payload.request)
            let candidate = try GenerationCandidate(draft: PreparedTextbookDraft(data: payload.draft, for: request),
                invocation: GenerationInvocation(id: payload.generator.id, provider: payload.generator.provider, model: payload.generator.model))
            let response = try GenerationReviewResponse(data: payload.review,
                invocation: GenerationInvocation(id: payload.reviewer.id, provider: payload.reviewer.provider, model: payload.reviewer.model))
            reviewed = try ReviewedTextbookDraft(request: request, candidate: candidate, response: response)
            bookID = payload.bookID; version = payload.version; createdAt = payload.createdAt
            self.data = data; digest = GenerationEncoding.digest(data)
        } catch { throw GeneratedTextbookStoreError.corrupted }
    }
}

public protocol GeneratedTextbookStoring: Sendable {
    func save(_ record: GeneratedTextbookRecord, expectedPreviousVersion: Int) async throws
    func record(bookID: UUID, version: Int) async throws -> GeneratedTextbookRecord?
}

public struct GeneratedTextbookCursor: Equatable, Sendable {
    public let bookID: UUID
    public let version: Int

    public init(bookID: UUID, version: Int) { self.bookID = bookID; self.version = version }
}

// Only the store actor uses this handle; SQLite never escapes its isolation.
private final class GeneratedTextbookConnection: @unchecked Sendable {
    let pointer: OpaquePointer
    init(_ pointer: OpaquePointer) { self.pointer = pointer }
    deinit { sqlite3_close_v2(pointer) }
}

public actor GeneratedTextbookStore: GeneratedTextbookStoring {
    private let connection: GeneratedTextbookConnection
    private static let tableSchema = """
        CREATE TABLE textbooks (
            book_id TEXT NOT NULL,
            version INTEGER NOT NULL CHECK(version > 0),
            payload BLOB NOT NULL,
            digest TEXT NOT NULL,
            PRIMARY KEY(book_id, version)
        )
        """

    public init(url: URL) throws {
        do { try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true) }
        catch { throw GeneratedTextbookStoreError.unavailable }
        var opened: OpaquePointer?
        guard sqlite3_open_v2(url.path, &opened, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX, nil) == SQLITE_OK,
              let opened else {
            if let opened { sqlite3_close_v2(opened) }
            throw GeneratedTextbookStoreError.unavailable
        }
        connection = GeneratedTextbookConnection(opened)
        sqlite3_busy_timeout(opened, 2_000)
        guard try Self.scalar(opened, "PRAGMA quick_check") == "ok" else { throw GeneratedTextbookStoreError.corrupted }
        let version = try Self.schemaVersion(opened)
        guard version == 0 || version == 1 else { throw GeneratedTextbookStoreError.unsupportedSchema(version) }
        if version == 0 {
            try Self.execute(opened, "BEGIN IMMEDIATE")
            do {
                let lockedVersion = try Self.schemaVersion(opened)
                if lockedVersion == 0 {
                    guard try Self.scalar(opened, "SELECT count(*) FROM sqlite_master WHERE name NOT LIKE 'sqlite_%'") == "0" else {
                        throw GeneratedTextbookStoreError.corrupted
                    }
                    try Self.execute(opened, Self.tableSchema + "; PRAGMA user_version = 1;")
                } else if lockedVersion != 1 { throw GeneratedTextbookStoreError.unsupportedSchema(lockedVersion) }
                try Self.execute(opened, "COMMIT")
            } catch {
                try? Self.execute(opened, "ROLLBACK")
                throw error
            }
        }
        // Merely having the expected columns is insufficient: missing uniqueness
        // constraints would undermine immutable version identities.
        guard try Self.scalar(opened, "SELECT sql FROM sqlite_master WHERE type='table' AND name='textbooks'") == Self.tableSchema,
              try Self.scalar(opened, "SELECT count(*) FROM sqlite_master WHERE name NOT LIKE 'sqlite_%'") == "1" else {
            throw GeneratedTextbookStoreError.corrupted
        }
    }

    /// Compare-and-append under one database lock. Existing versions are immutable;
    /// retrying the exact same bytes is idempotent, even after a newer version exists.
    public func save(_ record: GeneratedTextbookRecord, expectedPreviousVersion: Int) throws {
        guard expectedPreviousVersion >= 0, expectedPreviousVersion < Int(Int32.max),
              record.version == expectedPreviousVersion + 1 else { throw GeneratedTextbookStoreError.invalidVersion }
        try write(record, expectedPreviousVersion: expectedPreviousVersion)
    }

    // Used only by the separate shared library. A chosen source version may be
    // imported without inventing earlier versions; normal generation stays contiguous.
    func importSharedVersion(_ record: GeneratedTextbookRecord) throws {
        try write(record, expectedPreviousVersion: nil)
    }

    private func write(_ record: GeneratedTextbookRecord, expectedPreviousVersion: Int?) throws {
        let db = connection.pointer
        try Self.execute(db, "BEGIN IMMEDIATE")
        do {
            if let existing = try self.record(bookID: record.bookID, version: record.version) {
                guard existing.data == record.data else { throw GeneratedTextbookStoreError.conflictingVersion }
            } else {
                if let expectedPreviousVersion {
                    let latest = try Self.prepare(db, "SELECT COALESCE(MAX(version), 0) FROM textbooks WHERE book_id = ?")
                    defer { sqlite3_finalize(latest) }
                    try Self.bind(record.bookID.uuidString, at: 1, in: latest)
                    guard sqlite3_step(latest) == SQLITE_ROW, sqlite3_column_type(latest, 0) == SQLITE_INTEGER else {
                        throw GeneratedTextbookStoreError.corrupted
                    }
                    guard sqlite3_column_int64(latest, 0) == Int64(expectedPreviousVersion) else {
                        throw GeneratedTextbookStoreError.conflictingVersion
                    }
                }
                let insert = try Self.prepare(db, "INSERT INTO textbooks(book_id, version, payload, digest) VALUES (?, ?, ?, ?)")
                defer { sqlite3_finalize(insert) }
                try Self.bind(record.bookID.uuidString, at: 1, in: insert)
                try Self.bind(record.digest, at: 4, in: insert)
                guard sqlite3_bind_int64(insert, 2, Int64(record.version)) == SQLITE_OK,
                      record.data.withUnsafeBytes({ sqlite3_bind_blob(insert, 3, $0.baseAddress, Int32($0.count), Self.transient) }) == SQLITE_OK,
                      sqlite3_step(insert) == SQLITE_DONE else { throw GeneratedTextbookStoreError.unavailable }
            }
            try Self.execute(db, "COMMIT")
        } catch {
            try? Self.execute(db, "ROLLBACK")
            throw error
        }
    }

    public func record(bookID: UUID, version: Int) throws -> GeneratedTextbookRecord? {
        guard (1...Int(Int32.max)).contains(version) else { throw GeneratedTextbookStoreError.invalidVersion }
        let statement = try Self.prepare(connection.pointer, "SELECT payload, digest FROM textbooks WHERE book_id = ? AND version = ?")
        defer { sqlite3_finalize(statement) }
        try Self.bind(bookID.uuidString, at: 1, in: statement)
        guard sqlite3_bind_int64(statement, 2, Int64(version)) == SQLITE_OK else { throw GeneratedTextbookStoreError.unavailable }
        switch sqlite3_step(statement) {
        case SQLITE_DONE: return nil
        case SQLITE_ROW:
            let size = Int(sqlite3_column_bytes(statement, 0))
            guard sqlite3_column_type(statement, 0) == SQLITE_BLOB,
                  size > 0, size <= GeneratedTextbookRecord.maximumBytes,
                  let pointer = sqlite3_column_blob(statement, 0),
                  sqlite3_column_type(statement, 1) == SQLITE_TEXT,
                  let digestPointer = sqlite3_column_text(statement, 1) else { throw GeneratedTextbookStoreError.corrupted }
            let data = Data(bytes: pointer, count: size)
            let digest = String(cString: digestPointer)
            guard digest == GenerationEncoding.digest(data) else { throw GeneratedTextbookStoreError.corrupted }
            let record = try GeneratedTextbookRecord(data: data)
            guard record.bookID == bookID, record.version == version else { throw GeneratedTextbookStoreError.corrupted }
            return record
        default: throw GeneratedTextbookStoreError.corrupted
        }
    }

    /// Bounded keyset pagination. New versions appear on refresh; old versions
    /// remain independently readable. Validate each payload before exposing it.
    public func records(after cursor: GeneratedTextbookCursor? = nil, limit: Int = 20) throws -> [GeneratedTextbookRecord] {
        guard (1...20).contains(limit), cursor.map({ $0.version > 0 }) ?? true else {
            throw GeneratedTextbookStoreError.invalidVersion
        }
        let query = """
            SELECT book_id, version FROM textbooks
            WHERE book_id > ? OR (book_id = ? AND version < ?)
            ORDER BY book_id ASC, version DESC LIMIT ?
            """
        let statement = try Self.prepare(connection.pointer, query)
        defer { sqlite3_finalize(statement) }
        try Self.bind(cursor?.bookID.uuidString ?? "", at: 1, in: statement)
        try Self.bind(cursor?.bookID.uuidString ?? "", at: 2, in: statement)
        guard sqlite3_bind_int64(statement, 3, Int64(cursor?.version ?? 0)) == SQLITE_OK,
              sqlite3_bind_int64(statement, 4, Int64(limit)) == SQLITE_OK else { throw GeneratedTextbookStoreError.unavailable }
        var result: [GeneratedTextbookRecord] = []
        while true {
            switch sqlite3_step(statement) {
            case SQLITE_DONE: return result
            case SQLITE_ROW:
                guard sqlite3_column_type(statement, 0) == SQLITE_TEXT,
                      let text = sqlite3_column_text(statement, 0), let id = UUID(uuidString: String(cString: text)),
                      sqlite3_column_type(statement, 1) == SQLITE_INTEGER else { throw GeneratedTextbookStoreError.corrupted }
                let version = Int(sqlite3_column_int64(statement, 1))
                guard let record = try record(bookID: id, version: version) else { throw GeneratedTextbookStoreError.corrupted }
                result.append(record)
            default: throw GeneratedTextbookStoreError.corrupted
            }
        }
    }

    private static var transient: sqlite3_destructor_type { unsafeBitCast(-1, to: sqlite3_destructor_type.self) }

    private static func bind(_ text: String, at index: Int32, in statement: OpaquePointer) throws {
        guard text.withCString({ sqlite3_bind_text(statement, index, $0, -1, transient) }) == SQLITE_OK else {
            throw GeneratedTextbookStoreError.unavailable
        }
    }

    private static func schemaVersion(_ db: OpaquePointer) throws -> Int {
        guard let value = Int(try scalar(db, "PRAGMA user_version")) else { throw GeneratedTextbookStoreError.corrupted }
        return value
    }

    private static func execute(_ db: OpaquePointer, _ sql: String) throws {
        guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else { throw GeneratedTextbookStoreError.unavailable }
    }

    private static func prepare(_ db: OpaquePointer, _ sql: String) throws -> OpaquePointer {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK, let statement else {
            throw GeneratedTextbookStoreError.corrupted
        }
        return statement
    }

    private static func scalar(_ db: OpaquePointer, _ sql: String) throws -> String {
        let statement = try prepare(db, sql)
        defer { sqlite3_finalize(statement) }
        guard sqlite3_step(statement) == SQLITE_ROW, let text = sqlite3_column_text(statement, 0) else {
            throw GeneratedTextbookStoreError.corrupted
        }
        return String(cString: text)
    }
}
