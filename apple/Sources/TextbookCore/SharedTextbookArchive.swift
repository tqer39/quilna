import Foundation
import Darwin

public enum SharedTextbookError: Error, Equatable, Sendable, LocalizedError {
    case invalid, unsupportedFormat, unsupportedContents, tooLarge, unreadableFile, busy

    public var errorDescription: String? {
        switch self {
        case .invalid: "教材ファイルの内容や出典の対応を確認できません。取り込みませんでした。"
        case .unsupportedFormat: "未対応の教材ファイルです。TsumikiTextから書き出したJSONを選んでください。"
        case .unsupportedContents: "共有形式で扱えない追加情報が含まれています。書き出し・取り込みは行いませんでした。"
        case .tooLarge: "教材ファイルが大きすぎます。540,000バイト以下のファイルを選んでください。"
        case .unreadableFile: "教材ファイルを読めません。通常のJSONファイルを選んで再試行してください。"
        case .busy: "前の教材ファイルの処理を待っています。完了後にもう一度操作してください。"
        }
    }
}

/// Only the validated immutable textbook record crosses this boundary. Answer
/// history, account/session stores and arbitrary JSON fields are never encoded.
public struct SharedTextbookArchive: Sendable {
    private struct Envelope: Codable {
        let format: String
        let schemaVersion: Int
        let record: Data
    }
    public static let maximumBytes = 540_000
    public let record: GeneratedTextbookRecord
    public let review: GenerationReview
    public let data: Data

    /// Content-bound recipient identity, distinct from locally generated books.
    /// The original book UUID and exact version remain in `record`.
    public var textbook: Textbook {
        let original = record.textbook
        return Textbook(id: "shared-" + record.digest, version: original.version,
                        title: original.title, sections: original.sections)
    }

    public init(record: GeneratedTextbookRecord) throws {
        let known = try GeneratedTextbookRecord(reviewed: record.reviewed, bookID: record.bookID,
                                               version: record.version, createdAt: record.createdAt)
        try SharingJSON.requireKnownFields(record.data, encoded: known.data)
        let reviewed = record.reviewed
        try SharingJSON.requireKnownFields(reviewed.request.data,
            encoded: GenerationEncoding.encode(reviewed.request.value))
        try SharingJSON.requireKnownFields(reviewed.candidate.draft.data,
            encoded: GenerationEncoding.encode(reviewed.candidate.draft.value))
        let review = try GenerationEncoding.decode(GenerationReview.self, from: reviewed.reviewResponse.data)
        try SharingJSON.requireKnownFields(reviewed.reviewResponse.data, encoded: GenerationEncoding.encode(review))
        self.record = record
        self.review = review
        data = try GenerationEncoding.encode(Envelope(format: "TsumikiText", schemaVersion: 1, record: record.data))
        guard data.count <= Self.maximumBytes else { throw SharedTextbookError.tooLarge }
    }

    public init(data: Data) throws {
        guard data.count <= Self.maximumBytes else { throw SharedTextbookError.tooLarge }
        do {
            try SharingJSON.rejectDuplicateKeys(data)
            let envelope = try GenerationEncoding.decode(Envelope.self, from: data)
            guard envelope.format == "TsumikiText", envelope.schemaVersion == 1 else {
                throw SharedTextbookError.unsupportedFormat
            }
            try SharingJSON.requireKnownFields(data, encoded: GenerationEncoding.encode(envelope))
            try self.init(record: GeneratedTextbookRecord(data: envelope.record))
        } catch let error as SharedTextbookError { throw error }
        catch GenerationError.responseTooLarge { throw SharedTextbookError.tooLarge }
        catch { throw SharedTextbookError.invalid }
    }

    /// Bounded regular-file read. Nonblocking open plus fstat refuses FIFOs,
    /// directories and symlinks without trusting a racy URL size precheck.
    /// The caller owns any security-scoped URL access for the duration.
    public static func read(from url: URL) throws -> SharedTextbookArchive {
        guard url.isFileURL else { throw SharedTextbookError.unreadableFile }
        let fd = url.withUnsafeFileSystemRepresentation { path in
            path.map { Darwin.open($0, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC) } ?? -1
        }
        guard fd >= 0 else { throw SharedTextbookError.unreadableFile }
        defer { Darwin.close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG else {
            throw SharedTextbookError.unreadableFile
        }
        guard info.st_size >= 0, info.st_size <= maximumBytes else { throw SharedTextbookError.tooLarge }
        var data = Data(), buffer = [UInt8](repeating: 0, count: 16_384)
        while true {
            try Task.checkCancellation()
            let count = buffer.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress, min($0.count, maximumBytes + 1 - data.count)) }
            if count < 0 {
                if errno == EINTR { continue }
                throw SharedTextbookError.unreadableFile
            }
            if count == 0 { break }
            data.append(contentsOf: buffer.prefix(count))
            guard data.count <= maximumBytes else { throw SharedTextbookError.tooLarge }
        }
        return try SharedTextbookArchive(data: data)
    }
}

private enum SharingJSON {
    static func requireKnownFields(_ data: Data, encoded: Data) throws {
        try rejectDuplicateKeys(data)
        guard let actual = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let known = try JSONSerialization.jsonObject(with: encoded) as? [String: Any],
              NSDictionary(dictionary: actual).isEqual(to: known) else {
            throw SharedTextbookError.unsupportedContents
        }
    }

    // A value-only JSON decode loses duplicate keys and their hidden bytes.
    // Scan string tokens before decoding, comparing decoded object-key names
    // (including escaped spellings). Foundation then validates the full syntax.
    static func rejectDuplicateKeys(_ data: Data) throws {
        let bytes = Array(data)
        var frames: [Set<String>?] = [], index = 0
        func whitespace(_ byte: UInt8) -> Bool { [9, 10, 13, 32].contains(byte) }
        while index < bytes.count {
            let byte = bytes[index]
            if byte == 123 || byte == 91 {
                guard frames.count < 32 else { throw SharedTextbookError.invalid }
                frames.append(byte == 123 ? Set<String>() : nil)
                index += 1
            } else if byte == 125 || byte == 93 {
                guard !frames.isEmpty else { throw SharedTextbookError.invalid }
                frames.removeLast(); index += 1
            } else if byte == 34 {
                let start = index
                index += 1
                while index < bytes.count, bytes[index] != 34 {
                    index += bytes[index] == 92 ? 2 : 1
                }
                guard index < bytes.count else { throw SharedTextbookError.invalid }
                index += 1
                var next = index
                while next < bytes.count, whitespace(bytes[next]) { next += 1 }
                if next < bytes.count, bytes[next] == 58 {
                    guard let last = frames.indices.last, var keys = frames[last] else {
                        throw SharedTextbookError.invalid
                    }
                    let key = try JSONDecoder().decode(String.self, from: Data(bytes[start..<index]))
                    guard keys.insert(key).inserted else { throw SharedTextbookError.unsupportedContents }
                    frames[last] = keys
                }
            } else { index += 1 }
        }
        guard frames.isEmpty else { throw SharedTextbookError.invalid }
    }
}

/// Separate storage and learning identity keep imported data out of the
/// creator's local library and the recipient's pre-existing answer history.
public protocol SharedTextbookStoring: Sendable {
    func importArchive(_ archive: SharedTextbookArchive) async throws
    func archives(after cursor: GeneratedTextbookCursor?, limit: Int) async throws -> [SharedTextbookArchive]
}

public actor SharedTextbookStore: SharedTextbookStoring {
    private let store: GeneratedTextbookStore
    public init(directory: URL) throws {
        store = try GeneratedTextbookStore(url: directory.appendingPathComponent("shared-textbooks.sqlite"))
    }
    public func importArchive(_ archive: SharedTextbookArchive) async throws {
        try await store.importSharedVersion(archive.record)
    }
    public func archives(after cursor: GeneratedTextbookCursor? = nil, limit: Int = 20) async throws -> [SharedTextbookArchive] {
        try await store.records(after: cursor, limit: limit).map { try SharedTextbookArchive(record: $0) }
    }
}
