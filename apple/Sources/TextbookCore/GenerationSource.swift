import Foundation
import CryptoKit

public enum GenerationError: Error, Equatable, Sendable, LocalizedError {
    case invalidSource, staleTranslation, invalidRequest, invalidDraft
    case invalidCitation, invalidPrerequisite, ambiguousOptions
    case reviewMismatch, incompleteReview, rejectedReview
    case responseTooLarge, notConfigured

    public var errorDescription: String? {
        switch self {
        case .invalidSource: "出典または抜粋を確認できません。原文から範囲を選び直してください。"
        case .staleTranslation: "翻訳と原文の版が一致しません。出典を選び直してください。"
        case .invalidRequest: "生成依頼の件数・文字量・形式を確認してください。"
        case .invalidDraft: "生成された教材の構成を確認できません。"
        case .invalidCitation: "生成内容の引用が、選んだ出典の抜粋と一致しません。"
        case .invalidPrerequisite: "前提となる節が未定義、または学習順序と矛盾しています。"
        case .ambiguousOptions: "同じ内容の選択肢があるため、この問題は保存できません。"
        case .reviewMismatch: "検証結果が今回の生成依頼・教材候補と一致しません。"
        case .incompleteReview: "必要な項目の独立検証が完了していません。"
        case .rejectedReview: "内容の検証で問題が見つかったため、教材は保存しませんでした。"
        case .responseTooLarge: "生成結果が読込上限を超えています。"
        case .notConfigured: "教材生成の接続先と利用条件が未設定です。外部への送信は行っていません。"
        }
    }
}

/// A link to the exact saved translation, not permission to send its text.
public struct GenerationTranslationLink: Codable, Equatable, Sendable {
    public let articleID: String
    public let sourceFingerprint: String
    public let targetLanguage: String
    public let translationDigest: String
}

/// Frozen local provenance. Only the explicitly selected original excerpt is input
/// to generation; source refresh/deletion cannot silently replace it afterwards.
public struct GenerationSource: Codable, Equatable, Sendable, Identifiable {
    public let id: UUID
    public let articleID: String
    public let feedID: String
    public let remoteID: String?
    public let title: String
    public let url: URL?
    public let publishedAt: Date?
    public let updatedAt: Date?
    public let capturedAt: Date
    public let sourceFingerprint: String
    public let excerpt: String
    public let translation: GenerationTranslationLink?

    public static let maximumExcerptBytes = 6_000

    public init(article: FeedArticle, excerpt: String, translation: ArticleTranslation? = nil,
                id: UUID = UUID(), capturedAt: Date = Date()) throws {
        guard GenerationValidation.text(excerpt, maximum: Self.maximumExcerptBytes),
              GenerationValidation.exactSubstring(excerpt, in: article.translationSourceBody) else {
            throw GenerationError.invalidSource
        }
        if let translation {
            guard translation.articleID == article.id,
                  translation.sourceFingerprint == article.sourceFingerprint else {
                throw GenerationError.staleTranslation
            }
            self.translation = GenerationTranslationLink(
                articleID: translation.articleID, sourceFingerprint: translation.sourceFingerprint,
                targetLanguage: translation.targetLanguage,
                translationDigest: GenerationEncoding.digest(try GenerationEncoding.encode(translation))
            )
        } else { self.translation = nil }
        self.id = id; articleID = article.id; feedID = article.feedID; remoteID = article.remoteID
        title = article.title; url = article.url; publishedAt = article.publishedAt; updatedAt = article.updatedAt
        self.capturedAt = capturedAt; sourceFingerprint = article.sourceFingerprint; self.excerpt = excerpt
        try validate()
    }

    // Restored records can validate their shape and linkage. Proving that an excerpt
    // came from the saved original happens at capture time, not from model output.
    func validate() throws {
        guard GenerationValidation.text(articleID, maximum: 1_024),
              GenerationValidation.text(feedID, maximum: 1_024),
              remoteID.map({ GenerationValidation.text($0, maximum: 4_096) }) ?? true,
              GenerationValidation.text(title, maximum: 2_000),
              GenerationValidation.text(excerpt, maximum: Self.maximumExcerptBytes),
              GenerationValidation.digest(sourceFingerprint),
              capturedAt.timeIntervalSinceReferenceDate.isFinite,
              publishedAt?.timeIntervalSinceReferenceDate.isFinite ?? true,
              updatedAt?.timeIntervalSinceReferenceDate.isFinite ?? true else {
            throw GenerationError.invalidSource
        }
        if let url {
            guard ["https", "http"].contains(url.scheme?.lowercased()),
                  url.host?.isEmpty == false, url.user == nil, url.password == nil,
                  url.absoluteString.utf8.count <= 4_096 else { throw GenerationError.invalidSource }
        }
        if let translation {
            guard translation.articleID == articleID, translation.sourceFingerprint == sourceFingerprint,
                  GenerationValidation.text(translation.targetLanguage, maximum: 64),
                  GenerationValidation.digest(translation.translationDigest) else {
                throw GenerationError.staleTranslation
            }
        }
    }
}

public struct GenerationRequest: Codable, Equatable, Sendable {
    public let schemaVersion: Int
    public let id: UUID
    public let learningGoal: String
    public let sources: [GenerationSource]

    public init(id: UUID = UUID(), learningGoal: String, sources: [GenerationSource]) throws {
        schemaVersion = 1; self.id = id; self.learningGoal = learningGoal; self.sources = sources
        try validate()
    }

    func validate() throws {
        guard schemaVersion == 1, GenerationValidation.text(learningGoal, maximum: 1_000),
              (1...3).contains(sources.count), Set(sources.map(\.id)).count == sources.count,
              Set(sources.map(\.articleID)).count == sources.count else { throw GenerationError.invalidRequest }
        for source in sources { try source.validate() }
    }
}

/// Retain these exact bytes for preview, transport and review binding. Sorted keys
/// improve readability but are NOT treated as cross-platform canonical JSON.
public struct PreparedGenerationRequest: Sendable, Equatable {
    public let value: GenerationRequest
    public let data: Data
    public let digest: String
    public static let maximumBytes = 48_000

    public init(_ request: GenerationRequest) throws {
        try self.init(data: GenerationEncoding.encode(request))
    }

    public init(data: Data) throws {
        guard data.count <= Self.maximumBytes else { throw GenerationError.responseTooLarge }
        let value: GenerationRequest
        do { value = try GenerationEncoding.decode(GenerationRequest.self, from: data) }
        catch { throw GenerationError.invalidRequest }
        try value.validate()
        self.value = value; self.data = data; digest = GenerationEncoding.digest(data)
    }
}

enum GenerationEncoding {
    static func encode<T: Encodable>(_ value: T) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        // Preserve Date's native reference origin, including fractional seconds.
        encoder.dateEncodingStrategy = .deferredToDate
        return try encoder.encode(value)
    }

    static func decode<T: Decodable>(_ type: T.Type, from data: Data) throws -> T {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .deferredToDate
        return try decoder.decode(type, from: data)
    }

    static func digest(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}

enum GenerationValidation {
    static func text(_ text: String, maximum: Int) -> Bool {
        !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && text.utf8.count <= maximum && !text.contains("\u{0}")
    }

    static func identifier(_ text: String) -> Bool {
        !text.isEmpty && text.utf8.count <= 64
            && text.utf8.allSatisfy { (48...57).contains($0) || (65...90).contains($0)
                || (97...122).contains($0) || $0 == 45 || $0 == 95 }
    }

    static func digest(_ text: String) -> Bool {
        text.utf8.count == 64 && text.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    static func exactSubstring(_ quote: String, in original: String) -> Bool {
        !quote.isEmpty && Data(original.utf8).range(of: Data(quote.utf8)) != nil
    }
}
